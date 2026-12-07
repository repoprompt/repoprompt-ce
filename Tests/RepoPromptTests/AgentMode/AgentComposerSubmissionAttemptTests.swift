import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptProviderQuota
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

@MainActor
final class AgentSessionComposerSubmitRuntimeTests: XCTestCase {
    private func boundFixture() -> (AgentSessionRuntimeStore.Scope, AgentTabSession, AgentSessionRuntimeStore.Command) {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        guard case let .unique(writer) = scope.resolveWriter(sessionID: session.activeAgentSessionID!),
              case let .success(command) = writer.admitCommand() else { fatalError("Invalid test writer") }
        return (scope, session, command)
    }

    private func attempt(_ target: AgentComposerSubmitTarget) -> AgentComposerSubmitAttempt {
        .init(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
    }

    private func firstSendTarget(_ source: AgentTabSession) -> AgentComposerSubmitTarget {
        .init(
            tabID: source.tabID, route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(source), expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil, expectedBindingTransitionGeneration: source.bindingTransitionGeneration,
            expectedRunState: .idle, expectedRunID: nil, expectedRunAttemptID: nil,
            expectedSubmissionToken: source.composerSubmissionToken, expectedInitialStartLocation: .local
        )
    }

    func testAdmittedComposerIgnoresPresenterDepartureAndStillHonorsStop() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected a composer claim")
        }
        claim.cancellation.admitProducer()
        defer { claim.cancellation.releaseProducer() }
        defer { scope.submissions.release(claim) }
        let fence = try XCTUnwrap(claim.cancellation.pendingStartFence(for: session))
        XCTAssertFalse(claim.cancellation.withdrawForPresentationDeparture(on: session))
        XCTAssertTrue(fence.permitsStart(of: session))
        XCTAssertTrue(claim.cancellation.withdraw(on: session))
        XCTAssertFalse(fence.permitsStart(of: session))
    }

    func testPendingCapabilityPrecedesPublicationAndNeverManufacturesAnAttempt() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        var published = false
        let attachment = scope.presentation.attach(session, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in },
            composerClaim: { candidate in
                guard candidate.activeComposerSubmitAttempt != nil else { return }
                published = true
                XCTAssertNotNil(candidate.composerStartCancellation)
                XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                    session: candidate, endpointMatchesGrant: true, isClosing: false
                )), .pendingStart)
            }
        ))
        defer { scope.presentation.detach(attachment) }
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command, awaitsExecutor: true) else { return XCTFail("Expected claim") }
        XCTAssertTrue(published)
        XCTAssertFalse(session.runState.isActive)
        XCTAssertTrue(session.blocksOwnedSubagentCleanup, "A claimed composer start is already live before provider admission")
        let fence = try XCTUnwrap(claim.cancellation.pendingStartFence(for: session))
        XCTAssertTrue(claim.cancellation.withdraw(on: session))
        XCTAssertFalse(fence.permitsStart(of: session))
        XCTAssertFalse(claim.cancellation.beginExecution(), "A late executor cannot acquire cancelled work")
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertNil(session.activeRunAttemptID)
        XCTAssertNil(session.lastTerminalCommitRevision)
        XCTAssertNil(session.activeComposerSubmitAttempt)
        XCTAssertNil(session.composerStartCancellation)
        XCTAssertFalse(session.blocksOwnedSubagentCleanup)
    }

    func testLifecycleMutationClaimIsNotAnAdvertisedPendingInput() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command, allowsPendingStartWithdrawal: false) else { return XCTFail("Expected mutation claim") }
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )), .blocked(.targetBusy))
        XCTAssertFalse(claim.cancellation.withdraw(on: session), "Quiescing queued work must not withdraw the owning lifecycle mutation")
        session.stopState.invalidateScheduledStarts()
        XCTAssertTrue(scope.submissions.isCurrent(claim))
        XCTAssertTrue(scope.submissions.release(claim))
        XCTAssertTrue(claim.cancellation.isFinalized)
        XCTAssertNil(session.composerStartCancellation)
    }

    func testWithdrawRestoresOnceAboveNewTypingButJoinsTheRealProducer() async throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        let submission = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "original")
        guard case let .claimed(claim) = scope.submissions.claim(submission, command: command) else { return XCTFail("Expected claim") }
        claim.cancellation.oweDraftRestoration("original")
        session.draftText = "newer typing"
        let gate = AgentSessionLinkStopSignal<Void>()
        let fence = try XCTUnwrap(claim.cancellation.pendingStartFence(for: session))
        var reachedPrologue = false
        claim.cancellation.retainProducer()
        let producer = Task {
            await gate.value()
            if fence.permitsStart(of: session) { reachedPrologue = true }
            claim.cancellation.releaseProducer()
        }
        XCTAssertTrue(scope.submissions.release(claim))
        XCTAssertTrue(claim.cancellation.withdraw(on: session))
        XCTAssertFalse(claim.cancellation.withdraw(on: session))
        claim.cancellation.restoreOwedDraftIfNeeded()
        XCTAssertEqual(session.draftText, "original\nnewer typing")
        XCTAssertNil(session.activeComposerSubmitAttempt)
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertTrue(session.isComposerSubmissionInFlight, "Hiding a claim is not a producer-drain receipt")
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.pendingStart))
        gate.finish(())
        await producer.value
        await claim.cancellation.finalized.value()
        XCTAssertFalse(reachedPrologue)
        XCTAssertTrue(claim.cancellation.isFinalized)
        XCTAssertFalse(session.isComposerSubmissionInFlight)
        XCTAssertNil(session.activeRunAttemptID)
    }

    func testPresentationDepartureWithdrawsUnsentSteerWithoutStoppingItsOriginalRun() throws {
        let (scope, session, command) = boundFixture()
        let runID = UUID()
        session.installRunID(runID)
        session.beginRunAttempt(source: "unsent-steer")
        session.runState = .running
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected exact steer claim")
        }
        defer { scope.submissions.release(claim) }
        claim.cancellation.oweDraftRestoration("unsent steer")
        let stopFence = AgentRunStartStopFence(session: session)

        XCTAssertTrue(claim.cancellation.withdrawForPresentationDeparture(on: session))
        XCTAssertFalse(scope.submissions.isCurrent(claim))
        XCTAssertEqual(session.draftText, "unsent steer")
        XCTAssertEqual(session.runID, runID)
        XCTAssertEqual(session.activeRunAttemptID, attemptID)
        XCTAssertTrue(session.runState.isActive)
        XCTAssertTrue(stopFence.permitsStart(of: session))
    }

    func testInitialPreparationCapabilityDoesNotAuthorizeGenericLocationChanges() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        defer { scope.submissions.release(claim) }
        session.isPreparingInitialWorktree = true
        XCTAssertFalse(claim.cancellation.canWithdraw(on: session))
        claim.cancellation.ownsInitialPreparation(on: session)
        XCTAssertTrue(claim.cancellation.canWithdraw(on: session))
        session.isChangingExecutionLocation = true
        XCTAssertFalse(claim.cancellation.canWithdraw(on: session))
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )), .blocked(.targetBusy))
        session.isChangingExecutionLocation = false
        session.isPreparingInitialWorktree = false
    }

    func testRunPrologueUpgradesComposerStopWithoutRestoringSentInput() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        defer { scope.submissions.release(claim) }
        claim.cancellation.oweDraftRestoration("sent")
        claim.cancellation.retainProducer()
        XCTAssertTrue(scope.submissions.release(claim))
        _ = session.beginRunAttempt(source: "pending-start-test")
        session.installRunID(UUID())
        session.runState = .running
        XCTAssertTrue(claim.cancellation.didLaunch)
        XCTAssertFalse(claim.cancellation.withdraw(on: session))
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )), .activeRun)
        XCTAssertFalse(session.isComposerSubmissionInFlight)
        let nextTarget = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(next) = scope.submissions.claim(attempt(nextTarget), command: command) else { return XCTFail("Launched input retained the composer") }
        XCTAssertTrue(scope.submissions.release(next))
        claim.cancellation.releaseProducer()
        XCTAssertEqual(session.draftText, "")
        session.runState = .cancelled
    }

    func testActiveRunAdmittedProducerRetainsClaimUntilLaunchOrRelease() throws {
        let (scope, session, command) = boundFixture()
        let attemptID = session.beginRunAttempt(source: "active-run-producer-test")
        session.installRunID(UUID())
        session.runState = .running

        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected claim on active session")
        }
        defer { scope.submissions.release(claim) }
        claim.cancellation.retainProducer()
        XCTAssertTrue(scope.submissions.release(claim))

        // Admitting a producer on an already-active run must keep the claim alive (not finalize
        // on release) while still classifying Stop as .activeRun.
        XCTAssertFalse(claim.cancellation.didLaunch)
        XCTAssertTrue(claim.cancellation.allowsActiveRunStopClassification)
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertTrue(session.composerStartCancellation === claim.cancellation)
        XCTAssertTrue(session.isComposerSubmissionInFlight)
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )), .activeRun)

        // When an async restart path (e.g. .restartClaudeForImages) stops the old run before
        // relaunching, the retained producer must continue blocking competing claims until it
        // either launches or releases.
        session.endRunAttempt(ifCurrent: attemptID, source: "active-run-producer-test")
        session.runState = .cancelled
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertTrue(session.composerStartCancellation === claim.cancellation)
        XCTAssertTrue(session.isComposerSubmissionInFlight)
        XCTAssertNil(scope.submissions.programmaticTarget(command), "New programmatic target must be refused while active-run producer is still held")
        if case .claimed = scope.submissions.claim(attempt(target), command: command) {
            return XCTFail("Competing claim must not enter while active-run producer is still held")
        }

        claim.cancellation.releaseProducer()
        XCTAssertTrue(claim.cancellation.isFinalized)
        XCTAssertNil(session.composerStartCancellation)
        XCTAssertFalse(session.isComposerSubmissionInFlight)
        let nextTarget = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(next) = scope.submissions.claim(attempt(nextTarget), command: command) else {
            return XCTFail("Releasing the retained producer must allow a successor claim")
        }
        XCTAssertTrue(scope.submissions.release(next))
    }

    func testDestinationAliasWithdrawsSourceAndRebindingFailsClosed() throws {
        let scope = AgentSessionRuntimeStore().makeScope()
        let source = AgentTabSession(tabID: UUID())
        let destination = AgentTabSession(tabID: UUID())
        scope.replaceSessions([source.tabID: source, destination.tabID: destination])
        destination.installPersistentSessionBinding(.init(tabID: destination.tabID, sessionID: UUID(), workspaceID: UUID()))
        destination.hasLoadedPersistedState = true
        destination.recordRestorationAuthoritative(.persistedPayloadApplied)
        guard case let .claimed(claim) = scope.submissions.claim(attempt(firstSendTarget(source))) else { return XCTFail("Expected claim") }
        defer { scope.submissions.release(claim) }
        XCTAssertTrue(scope.submissions.alias(claim, to: destination))
        XCTAssertNil(scope.submissions.dispatchCommand(for: claim, on: source))
        XCTAssertTrue(scope.submissions.dispatchCommand(for: claim, on: destination)?.isCurrent == true)
        claim.cancellation.oweDraftRestoration("source draft")
        destination.draftText = "destination draft"
        let fence = try XCTUnwrap(claim.cancellation.pendingStartFence(for: destination))
        XCTAssertTrue(claim.cancellation.withdraw(on: destination))
        XCTAssertFalse(fence.permitsStart(of: destination))
        XCTAssertEqual(source.draftText, "source draft")
        XCTAssertEqual(destination.draftText, "destination draft")
        XCTAssertFalse(scope.submissions.isCurrent(claim))
        XCTAssertTrue(scope.submissions.release(claim))
        XCTAssertNil(destination.composerStartCancellation)

        guard case let .claimed(next) = scope.submissions.claim(attempt(firstSendTarget(source))) else { return XCTFail("Expected successor") }
        defer { scope.submissions.release(next) }
        XCTAssertTrue(scope.submissions.alias(next, to: destination))
        destination.installPersistentSessionBinding(.init(tabID: destination.tabID, sessionID: UUID(), workspaceID: UUID()))
        XCTAssertNil(scope.submissions.dispatchCommand(for: next, on: destination))
        XCTAssertFalse(next.cancellation.canWithdraw(on: source))
        XCTAssertFalse(next.cancellation.withdraw(on: source))
    }

    func testOldPendingAdmissionCannotWithdrawSuccessorClaim() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(first) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        let admission = AgentRunCancellationAdmission(
            scope: .pendingStart, session: session, binding: command.writer.binding,
            expectedOwnership: nil, expectedRunID: nil, cancellationGeneration: session.stopState.cancellationGeneration,
            pendingStartFence: nil, expectedComposerAttemptID: first.attempt.id, validateAndClaim: { command.isCurrent }
        )
        XCTAssertTrue(scope.submissions.release(first))
        let nextTarget = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(next) = scope.submissions.claim(attempt(nextTarget), command: command) else { return XCTFail("Expected successor") }
        defer { scope.submissions.release(next) }
        XCTAssertFalse(admission.claim(for: session))
        XCTAssertFalse(first.cancellation.withdraw(on: session))
        XCTAssertTrue(scope.submissions.isCurrent(next))
    }

    func testBlockedSteerRecoveryIsNotGatedByStopAdmissionOrWriterRetirement() throws {
        let (scope, session, command) = boundFixture()
        _ = session.beginRunAttempt(source: "existing-run")
        session.installRunID(UUID())
        session.runState = .running
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected steer claim") }
        defer { scope.submissions.release(claim) }
        claim.cancellation.oweDraftRestoration("blocked steer")
        session.draftText = "new text"
        scope.beginRetirement()
        XCTAssertFalse(claim.cancellation.withdraw(on: session))
        claim.cancellation.restoreOwedDraftIfNeeded(message: "Steer was refused.")
        claim.cancellation.restoreOwedDraftIfNeeded(message: "Late duplicate")
        XCTAssertEqual(session.draftText, "blocked steer\nnew text")
        session.runState = .cancelled
    }

    func testUnrelatedPrologueCannotDiscardBlockedComposerRecovery() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        defer { scope.submissions.release(claim) }
        claim.cancellation.oweDraftRestoration("not sent")
        _ = session.beginRunAttempt(source: "unrelated-follow-up")
        claim.cancellation.restoreOwedDraftIfNeeded(message: "The composer target changed.")
        XCTAssertEqual(session.draftText, "not sent")
    }

    func testTerminalOnlyBookkeepingCannotUpgradeOrReleaseAPendingProducer() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        claim.cancellation.retainProducer()
        XCTAssertTrue(scope.submissions.release(claim))
        _ = session.beginRunAttempt(source: "terminal-only-test", beginsProviderRun: false)
        XCTAssertFalse(claim.cancellation.didLaunch)
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertTrue(session.isComposerSubmissionInFlight)
        claim.cancellation.releaseProducer()
        XCTAssertTrue(claim.cancellation.isFinalized)
    }

    func testInternalPreparationCancellationDoesNotPoisonTheFinalStartFence() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        defer { scope.submissions.release(claim) }
        let advertised = try XCTUnwrap(claim.cancellation.pendingStartFence(for: session))
        session.stopState.invalidateScheduledStarts() // Internal location/start preparation, not Stop.
        XCTAssertFalse(advertised.permitsStart(of: session))
        XCTAssertTrue(scope.submissions.isCurrent(claim))
        let handedOff = try XCTUnwrap(claim.cancellation.pendingStartFence(for: session))
        XCTAssertTrue(handedOff.permitsStart(of: session))
        XCTAssertTrue(claim.cancellation.withdraw(on: session))
        XCTAssertFalse(handedOff.permitsStart(of: session))
        XCTAssertNil(claim.cancellation.pendingStartFence(for: session), "Stop may not refresh a deferred producer's fence")
    }

    func testDestinationCapabilitySurvivesSourceRemovalThenCleansUpIndependently() throws {
        func prepare() throws -> (AgentSessionRuntimeStore.Scope, AgentTabSession, AgentComposerStartCancellation) {
            let scope = AgentSessionRuntimeStore().makeScope()
            let source = AgentTabSession(tabID: UUID())
            let destination = AgentTabSession(tabID: UUID())
            scope.replaceSessions([source.tabID: source, destination.tabID: destination])
            destination.installPersistentSessionBinding(.init(tabID: destination.tabID, sessionID: UUID(), workspaceID: UUID()))
            destination.hasLoadedPersistedState = true
            destination.recordRestorationAuthoritative(.persistedPayloadApplied)
            guard case let .claimed(claim) = scope.submissions.claim(attempt(firstSendTarget(source))) else { throw NSError(domain: "pending", code: 1) }
            XCTAssertTrue(scope.submissions.alias(claim, to: destination))
            claim.cancellation.retainProducer()
            scope.submissions.release(claim)
            scope.replaceSessions([destination.tabID: destination])
            return (scope, destination, claim.cancellation)
        }
        let (scope, destination, start) = try prepare()
        XCTAssertNil(start.source)
        XCTAssertTrue(start.canWithdraw(on: destination), "The exact admitted destination remains stoppable")
        XCTAssertTrue(start.withdraw(on: destination))
        XCTAssertFalse(start.isFinalized)
        start.releaseProducer()
        XCTAssertTrue(start.isFinalized)
        XCTAssertNil(destination.composerStartCancellation)
        XCTAssertFalse(destination.isComposerSubmissionInFlight)
        withExtendedLifetime(scope) {}
    }

    func testProgrammaticClaimWithoutPresentationRotatesTokenAndNeverTouchesDraft() throws {
        let (scope, session, command) = boundFixture()
        session.draftText = "local draft"
        let generation = session.draftMutationGeneration
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        XCTAssertNil(target.expectedInitialStartLocation)
        XCTAssertEqual(target.expectedWriterIdentity, command.identity)
        let submission = attempt(target)
        guard case let .claimed(claim) = scope.submissions.claim(submission, command: command) else { return XCTFail("Expected claim") }
        XCTAssertTrue(scope.submissions.isCurrent(claim))
        XCTAssertNotEqual(session.composerSubmissionToken, target.expectedSubmissionToken)
        XCTAssertEqual(session.draftText, "local draft")
        XCTAssertEqual(session.draftMutationGeneration, generation)
        XCTAssertTrue(scope.submissions.release(claim))
        guard case let .rejected(reason) = scope.submissions.claim(submission, command: command) else { return XCTFail("Stale token accepted") }
        XCTAssertEqual(reason, .targetRejected(reason: "submission_token_mismatch"))
    }

    func testClaimPinsWriterButCleanupSurvivesRetirementAndCannotClearSuccessor() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else { return XCTFail("Expected claim") }
        scope.beginRetirement()
        XCTAssertFalse(scope.submissions.isCurrent(claim))
        XCTAssertNil(scope.submissions.programmaticTarget(command))
        XCTAssertTrue(command.writer.isCurrent)
        XCTAssertTrue(scope.submissions.release(claim))
        let successor = attempt(target)
        session.activeComposerSubmitAttempt = successor
        XCTAssertFalse(scope.submissions.release(claim))
        XCTAssertEqual(session.activeComposerSubmitAttempt?.id, successor.id)
        session.activeComposerSubmitAttempt = nil
    }

    func testReacquiredBindingRejectsOldTargetAndOldClaimCannotClearReplacementObject() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        scope.replaceSessions([:])
        scope.replaceSessions([session.tabID: session])
        XCTAssertFalse(command.isCurrent)
        guard case let .rejected(reason) = scope.submissions.claim(attempt(target)) else { return XCTFail("Old incarnation accepted") }
        XCTAssertEqual(reason, .targetRejected(reason: "writer_unavailable"))
        XCTAssertNil(session.activeComposerSubmitAttempt)
        guard case let .unique(writer) = scope.resolveWriter(sessionID: command.identity.sessionID),
              case let .success(current) = writer.admitCommand(),
              let newTarget = scope.submissions.programmaticTarget(current),
              case let .claimed(claim) = scope.submissions.claim(attempt(newTarget), command: current)
        else { return XCTFail("Expected reacquired writer") }
        let replacement = AgentTabSession(tabID: session.tabID)
        let replacementAttempt = attempt(newTarget)
        replacement.activeComposerSubmitAttempt = replacementAttempt
        scope.replaceSessions([replacement.tabID: replacement])
        XCTAssertFalse(scope.submissions.isCurrent(claim))
        XCTAssertTrue(scope.submissions.release(claim))
        XCTAssertNil(session.activeComposerSubmitAttempt)
        XCTAssertEqual(replacement.activeComposerSubmitAttempt?.id, replacementAttempt.id)
        replacement.activeComposerSubmitAttempt = nil
    }

    func testLocalUnboundClaimFollowsOnlyItsAdmittedCreationWriter() throws {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        session.initializeUnboundConversation()
        guard case let .claimed(claim) = scope.submissions.claim(attempt(firstSendTarget(session))) else {
            return XCTFail("Expected local claim")
        }
        XCTAssertNil(claim.command)

        let workspaceID = UUID()
        let creation = AgentSessionCreationClaim(workspaceID: workspaceID)
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: creation.sessionID, workspaceID: workspaceID))
        XCTAssertFalse(scope.submissions.isCurrent(claim), "Assigning a binding cannot transfer the pending input")

        let handle = try XCTUnwrap(session.acceptFreshCreation(creation, workspaceID: workspaceID))
        let command = try scope.admit(session: session, expectedWorkspaceID: workspaceID, requirement: .creation(handle))
        scope.submissions.bindFirstSendInPlace(claim, writer: command.writer)
        XCTAssertTrue(scope.submissions.isCurrent(claim))
        XCTAssertThrowsError(try scope.admit(session: session), "Ordinary input still requires the first configured save")
        XCTAssertTrue(scope.submissions.release(claim))
    }
}

@MainActor
final class AgentComposerSubmissionAttemptTests: XCTestCase {
    func testComposerProductionEqualityRejectsLiveTabChangeBeforePropsCatchUp() {
        let sourceTabID = UUID()
        let destinationTabID = UUID()

        XCTAssertTrue(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: sourceTabID
            )
        )
        XCTAssertFalse(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: destinationTabID
            )
        )
    }

    func testLatchSuppressesRapidSameTabCallbacksButAllowsAnotherTab() throws {
        var latch = AgentComposerSubmissionLatch()
        let firstSession = AgentModeViewModel.TabSession(tabID: UUID())
        let secondSession = AgentModeViewModel.TabSession(tabID: UUID())
        let firstTarget = makeTarget(session: firstSession)
        let secondTarget = makeTarget(session: secondSession)

        let firstAttempt = try XCTUnwrap(latch.begin(target: firstTarget, rawDraftSnapshot: "first"))

        XCTAssertTrue(latch.isLatched(for: firstSession.tabID))
        XCTAssertEqual(latch.activeAttemptID(for: firstSession.tabID), firstAttempt.id)
        XCTAssertNil(latch.begin(target: firstTarget, rawDraftSnapshot: "duplicate"))
        XCTAssertNotNil(latch.begin(target: secondTarget, rawDraftSnapshot: "second"))
    }

    func testMatchingCompletionClearsOnlyUnchangedInput() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertTrue(effects.shouldClearInput)
        XCTAssertNil(effects.blockedMessage)
        XCTAssertFalse(latch.isLatched(for: session.tabID))
    }

    func testNewerTypingAndDraftRestorationSurviveCompletion() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        // A programmatic restoration must advance the same revision even when the
        // resulting text happens to match the submitted text.
        latch.advanceInputRevision()
        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    func testTabSwitchPreventsOldCompletionFromClearingCurrentDraft() throws {
        var latch = AgentComposerSubmissionLatch()
        let sourceSession = AgentModeViewModel.TabSession(tabID: UUID())
        let currentSession = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: sourceSession), rawDraftSnapshot: "same text")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: currentSession.tabID,
            currentRawDraft: "same text"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    func testStaleCompletionCannotReleaseNewerAttempt() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let target = makeTarget(session: session)
        let oldAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "old", attemptID: UUID())
        )
        XCTAssertTrue(latch.cancel(oldAttempt))
        let newAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "new", attemptID: UUID())
        )

        let staleEffects = latch.complete(
            oldAttempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "new"
        )

        XCTAssertEqual(staleEffects, .stale)
        XCTAssertEqual(latch.activeAttemptID(for: session.tabID), newAttempt.id)
    }

    func testBlockedCompletionCannotOverwriteNewerNotice() throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "draft")
        )
        latch.advanceNoticeRevision()

        let effects = latch.complete(
            attempt,
            result: .blocked(message: "older notice"),
            currentTabID: session.tabID,
            currentRawDraft: "draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertNil(effects.blockedMessage)
    }

    private func makeTarget(session: AgentModeViewModel.TabSession) -> AgentComposerSubmitTarget {
        AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle,
            expectedRunID: nil,
            expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: .local
        )
    }
}

@MainActor
extension AgentComposerSubmissionAttemptTests {
    func testSavedScopeProvidersConstrainCandidatesAndSubmittedTarget() async throws {
        let backend = ComposerRoutingBackend(outcome: .preferClaude)
        let controller = ComposerRoutingCodexController()
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend, codexController: controller)
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        store.setModelRouterProvider(.claudeCode, scope: .subagent)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let text = "Implement parser and tests"
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: text)

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: text, claim: claim, session: session, destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, .codexExec)
        let primaryRequests = await backend.requests
        let primaryModelRequest = try XCTUnwrap(primaryRequests.first { $0.question.name == "model_route" })
        XCTAssertTrue(primaryModelRequest.question.choices.allSatisfy { $0.description.hasPrefix("Provider: codexExec;") })
        XCTAssertEqual(session.automationTurnAudit.last?.acceptedProviderRaw, "codexExec")
        try await AsyncTestWait.waitUntil("routed Codex turn dispatched or rejected", timeout: 5) {
            !controller.submittedModels.isEmpty || session.items.contains { $0.kind == .error }
        }
        XCTAssertEqual(controller.submittedModels, [CodexModelSpecifier(raw: session.selectedModelRaw).baseModel], session.items.map(\.text).joined(separator: "\n"))

        let child = try await viewModel.routeSubagentTargetIfEnabled(task: text, surface: .headless)
        XCTAssertEqual(child?.agentRaw, "claudeCode")
        let childRequests = await backend.requests.dropFirst(primaryRequests.count)
        let childModelRequest = try XCTUnwrap(childRequests.first { $0.question.name == "model_route" })
        XCTAssertTrue(childModelRequest.question.choices.allSatisfy { $0.description.hasPrefix("Provider: claudeCode;") })
    }

    func testSavedScopeProviderFallsBackOnlyWhenUnavailable() async throws {
        let (viewModel, store) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .selectLast))
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        store.setModelRouterProvider(.claudeCode, scope: .subagent)
        let configuration = store.modelRouterConfiguration()
        for scope in [AgentTaskRoutingScope.primarySession, .subagent] {
            let preferred: AgentProviderKind = scope == .primarySession ? .codexExec : .claudeCode
            XCTAssertEqual(AgentTaskRoutingCandidateBuilder.providers(
                for: scope, configuration: configuration, availability: viewModel.modelRouterAvailabilityContext
            ), [preferred])
            let fallback: AgentProviderKind = preferred == .codexExec ? .claudeCode : .codexExec
            let availability = AgentModelCatalog.AvailabilityContext(
                claudeCodeAvailable: fallback == .claudeCode, codexAvailable: fallback == .codexExec, openCodeAvailable: false
            )
            XCTAssertEqual(AgentTaskRoutingCandidateBuilder.providers(
                for: scope, configuration: configuration, availability: availability, surface: .headless
            ), [fallback])
            XCTAssertTrue(AgentTaskRoutingCandidateBuilder.providers(
                for: scope, configuration: configuration, availability: .none, surface: .headless
            ).isEmpty)
        }
    }

    func testAutoEffortFallbackKeepsManualComposerControlsForBothProviders() async throws {
        let defaults = UserDefaults.standard
        let keys = ["claudeCodeEffortLevel", "claudeCodeEffortLevelsByModelSlug"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        for unavailable in [false, true] {
            let backend = ComposerRoutingBackend(
                outcome: .selectLast,
                readiness: unavailable ? .needsConfiguration(generation: 1, reason: "No key") : .ready(generation: 1, policyVersion: "fake-v1")
            )
            let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
            store.setModelRouterEnabled(unavailable)
            store.setAutoEffortBackend(backend.id)
            store.setAutoEffortEnabled(true)
            await viewModel.modelRouterRuntime?.reconcileDemand()
            for provider in [AgentProviderKind.codexExec, .claudeCode] {
                let tabID = UUID()
                viewModel.test_setCurrentTabIDOverride(tabID)
                let session = viewModel.session(for: tabID)
                session.selectedAgent = provider
                session.selectedModelRaw = provider == .codexExec ? "gpt-6.1-sol-high" : "claude-opus-5-5"
                if !unavailable {
                    session.selectedWorkflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Custom workflow", template: "$ARGUMENTS")
                } else {
                    session.hasSentFirstMessage = true
                }
                viewModel.updateBindingsFromSession(session)
                let props = viewModel.makeComposerProps(tabID: tabID)
                XCTAssertEqual(props.autoEffortServiceName, backend.displayName)
                XCTAssertFalse(props.areModelControlsDisabled)
                XCTAssertEqual(props.manualEffortControl, provider == .codexExec ? .codex : .claude)

                if provider == .codexExec { viewModel.selectReasoningEffort(.low) }
                else { viewModel.setClaudeEffortLevel(.low) }
                let updated = viewModel.makeComposerProps(tabID: tabID)
                if provider == .codexExec { XCTAssertEqual(updated.selectedReasoningEffortRaw, "low") }
                else { XCTAssertEqual(updated.providerControls?.claudeTools?.effortLevel, .low) }
                XCTAssertTrue(store.autoEffortEnabled(), "Choosing a fallback must not disable global Auto Effort")
                session.saveDebounceTask?.cancel()
            }
        }
    }

    func testGlobalRouterOwnsFreshTaskModelPresentationUntilDisabled() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, id: .jev, displayName: "Jev")
        let decisions = ComposerRoutingBackend(outcome: .selectLast, id: .openAIDecisions, displayName: "Decisions by OpenAI")
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend, otherBackends: [decisions])
        await viewModel.modelRouterRuntime?.reconcileDemand()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeHaiku.rawValue

        let routedProps = viewModel.makeComposerProps(tabID: tabID)
        XCTAssertTrue(routedProps.isGlobalModelRouterControllingFreshTask)
        XCTAssertTrue(routedProps.areModelControlsDisabled)
        XCTAssertEqual(routedProps.automaticRouterServiceName, "Jev")
        XCTAssertNil(routedProps.autoEffortServiceName)
        XCTAssertNil(routedProps.manualEffortControl, "Router still owns the initial model and effort")
        XCTAssertEqual(session.selectedAgent, .claudeCode)
        XCTAssertEqual(session.selectedModelRaw, AgentModel.claudeHaiku.rawValue)

        let namePublished = expectation(description: "Composer shows the newly selected routing service")
        let observation = viewModel.ui.composer.$props
            .filter { $0.automaticRouterServiceName == "Decisions by OpenAI" }
            .prefix(1)
            .sink { _ in namePublished.fulfill() }
        store.setModelRouterBackend(.openAIDecisions)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        await fulfillment(of: [namePublished], timeout: 5)
        withExtendedLifetime(observation) {}
        let decisionsProps = viewModel.ui.composer.props
        XCTAssertTrue(decisionsProps.isGlobalModelRouterControllingFreshTask)
        XCTAssertEqual(decisionsProps.automaticRouterServiceName, "Decisions by OpenAI")

        store.setAutoEffortEnabled(true)
        XCTAssertEqual(viewModel.makeComposerProps(tabID: tabID).autoEffortServiceName, "Jev")
        store.setAutoEffortBackend(.openAIDecisions)
        XCTAssertEqual(viewModel.makeComposerProps(tabID: tabID).autoEffortServiceName, "Decisions by OpenAI")
        store.setAutoEffortEnabled(false)
        XCTAssertNil(viewModel.makeComposerProps(tabID: tabID).autoEffortServiceName)

        store.setModelRouterEnabled(false)

        let manualProps = viewModel.makeComposerProps(tabID: tabID)
        XCTAssertFalse(manualProps.isGlobalModelRouterControllingFreshTask)
        XCTAssertFalse(manualProps.areModelControlsDisabled)
        XCTAssertNil(manualProps.automaticRouterServiceName)
        XCTAssertEqual(session.selectedModelRaw, AgentModel.claudeHaiku.rawValue)
    }

    func testGlobalRouterOwnsFreshTaskWithSelectedPromptWorkflow() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Worktree Orchestrate",
            template: "$ARGUMENTS"
        )

        let props = viewModel.makeComposerProps(tabID: tabID)

        XCTAssertTrue(props.isGlobalModelRouterControllingFreshTask)
        XCTAssertTrue(props.areModelControlsDisabled)
    }

    func testMissingRouterCredentialPreservesPersistedEnablementIntent() async throws {
        let backend = ComposerRoutingBackend(
            outcome: .selectLast,
            readiness: .needsConfiguration(generation: 1, reason: "Validate a TypeSafe API key.")
        )
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)

        viewModel.handleModelRouterRuntimeChanged()

        XCTAssertTrue(store.modelRouterConfiguration().enabled)
        XCTAssertTrue(viewModel.modelRouterPillProps().isOn)
        XCTAssertTrue(viewModel.modelRouterPillProps().isAvailable)
        XCTAssertNotNil(viewModel.modelRouterPillProps().disabledReason)
    }

    func testMissingRouterCredentialUsesCurrentSelectionWithoutClearingIntent() async throws {
        let backend = ComposerRoutingBackend(
            outcome: .selectLast,
            readiness: .needsConfiguration(generation: 1, reason: "Validate a TypeSafe API key.")
        )
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement a parser")

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Implement a parser",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)
    }

    func testMissingRouterCredentialLeavesSubagentRoleDefaultInControl() async throws {
        let backend = ComposerRoutingBackend(
            outcome: .selectLast,
            readiness: .needsConfiguration(generation: 1, reason: "Validate a TypeSafe API key.")
        )
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)

        let routed = try await viewModel.routeSubagentTargetIfEnabled(task: "Explore the parser", surface: .general)
        XCTAssertNil(routed)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)
    }

    func testFakeReadyRouterCommitsSelectedExecutableTargetAtSubmitBoundary() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        let baseline = AgentRoutingExecutableTarget(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameters: session.acpModelParameterSelections
        )
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement a parser")
        XCTAssertNil(viewModel.modelRouterPillProps().routedModelDisplayName)

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Implement a parser",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        let selected = AgentRoutingExecutableTarget(
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameters: session.acpModelParameterSelections
        )
        XCTAssertNotEqual(selected, baseline)
        XCTAssertTrue(store.modelRouterConfiguration().enabled)
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) \(ClaudeCodeEffortLevel.parse(session.selectedClaudeEffortRaw)?.displayName ?? String())"
        )

        // Claude keeps its manual effort separately from the Codex-oriented selection field.
        session.selectedReasoningEffortRaw = nil
        session.selectedClaudeEffortRaw = ClaudeCodeEffortLevel.high.rawValue
        viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) High"
        )

        viewModel.selectedModelRaw = baseline.modelRaw
        XCTAssertEqual(session.selectedModelRaw, baseline.modelRaw)
        XCTAssertNil(viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName)
        viewModel.selectedModelRaw = selected.modelRaw
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) \(ClaudeCodeEffortLevel.parse(session.selectedClaudeEffortRaw)?.displayName ?? String())"
        )
        session.appendAutomationAudit(AgentAutomationTurnAudit(
            turnID: UUID(),
            createdAt: Date(),
            router: .init(configured: true, eligible: true, judgmentRequested: true, decision: .fallback),
            autoEffort: .init(configured: false, eligible: false, judgmentRequested: false, decision: .disabled),
            acceptedProviderRaw: session.selectedAgent.rawValue,
            acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: session.selectedReasoningEffortRaw
        ))
        viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
        XCTAssertNil(viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName)
    }

    func testCodexEffortSelectionRefreshesRoutedModelPillWithoutManualSync() async throws {
        let (viewModel, store) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .selectLast))
        store.setAutoEffortEnabled(false)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        viewModel.selectedAgent = .codexExec
        viewModel.selectedModelRaw = "gpt-6.1-sol"
        viewModel.selectReasoningEffort(.high)
        session.appendAutomationAudit(AgentAutomationTurnAudit(
            turnID: UUID(),
            createdAt: Date(),
            router: .init(
                configured: true, eligible: true, judgmentRequested: true, decision: .selected,
                chosenModelRaw: session.selectedModelRaw, chosenEffortRaw: "high"
            ),
            autoEffort: .init(configured: false, eligible: false, judgmentRequested: false, decision: .disabled),
            acceptedProviderRaw: session.selectedAgent.rawValue,
            acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: "high"
        ))
        viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) High"
        )

        // Exercise the same action as the effort picker, without manually publishing status pills.
        viewModel.selectReasoningEffort(.low)
        XCTAssertEqual(session.selectedReasoningEffortRaw, "low")
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) Low"
        )

        store.setAutoEffortEnabled(true)
        viewModel.selectReasoningEffort(.high)
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            viewModel.selectedModelDisplayName,
            "Auto Effort hides the manual fallback effort"
        )
        store.setAutoEffortEnabled(false)
        viewModel.selectReasoningEffort(.low)
        XCTAssertEqual(
            viewModel.ui.statusPills.snapshot.modelRouter.routedModelDisplayName,
            "\(viewModel.selectedModelDisplayName) Low"
        )
    }

    func testFakeRouterAbstentionSubmitsWithCurrentSelection() async throws {
        let backend = ComposerRoutingBackend(outcome: .abstain)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        let baseline = (session.selectedAgent, session.selectedModelRaw, session.selectedReasoningEffortRaw, session.acpModelParameterSelections)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Investigate a race")

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Investigate a race",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, baseline.0)
        XCTAssertEqual(session.selectedModelRaw, baseline.1)
        XCTAssertEqual(session.selectedReasoningEffortRaw, baseline.2)
        XCTAssertEqual(session.acpModelParameterSelections, baseline.3)
        XCTAssertNil(viewModel.modelRouterPillProps().routedModelDisplayName)
    }

    func testLowConfidenceModelRouteKeepsCurrentSelection() async throws {
        let backend = ComposerRoutingBackend(outcome: .lowConfidenceLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        let baseline = (session.selectedAgent, session.selectedModelRaw)
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Investigate a race")

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: "Investigate a race",
            claim: claim,
            session: session,
            destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, baseline.0)
        XCTAssertEqual(session.selectedModelRaw, baseline.1)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route"], "A low-confidence model pick must not proceed to effort routing")
        let offered = try XCTUnwrap(requests.first).question.choices.map(\.description)
        let weakModels = ["model: gpt-6-luna", "model: gpt-5.6-terra", "model: haiku", "model: sonnet"]
        let offersWeakModel = offered.contains { description in weakModels.contains { description.contains($0) } }
        XCTAssertFalse(offersWeakModel, "Primary sessions must not offer light or balanced models")
    }

    func testLongComposerTaskStillRoutesOnMaskedExcerpt() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        let text = "Implement a parser. password=private123 "
            + String(repeating: "background detail ", count: 300)
            + " Finally, add regression tests. token=lastsecret"
        let claim = try routingClaim(viewModel: viewModel, session: session, text: text)

        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(
            text: text, claim: claim, session: session, destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertEqual(requests.first?.textContext, requests.last?.textContext)
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("Implement a parser") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("add regression tests") })
        XCTAssertTrue(requests.allSatisfy { !$0.textContext.contains("private123") && !$0.textContext.contains("lastsecret") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.count <= AgentTaskRoutingTaskExcerpt.maximumCharacters })
        XCTAssertEqual(session.transcript.turns.first?.request?.text, text)
    }

    func testLongSubagentTaskStillRoutesOnBoundedExcerpt() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let task = "Investigate a concurrency bug. "
            + String(repeating: "background context ", count: 300)
            + " Finally, review the cancellation path."

        let selected = try await viewModel.routeSubagentTargetIfEnabled(task: task, surface: .general)

        XCTAssertNotNil(selected)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertTrue(requests.allSatisfy { $0.question.instructions.contains("delegated subagent session") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("concurrency bug") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("cancellation path") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext != task })
    }

    func testEffortAbstentionKeepsJevSelectedModelWithProviderDefaultEffort() async throws {
        let backend = ComposerRoutingBackend(outcome: .abstainEffort)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)

        let selected = try await viewModel.routeSubagentTargetIfEnabled(
            task: "Implement parser and tests", surface: .general
        )

        XCTAssertNotNil(selected)
        XCTAssertNil(selected?.reasoningEffortRaw)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
    }

    func testModelAbstentionLeavesSubagentRoleDefaultInControl() async throws {
        let backend = ComposerRoutingBackend(outcome: .abstain)
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        let selected = try await viewModel.routeSubagentTargetIfEnabled(
            task: "Implement parser and tests", surface: .general
        )
        XCTAssertNil(selected)
    }

    func testGlobalRouterRoutesSubagentRequestWithScopeGuidanceAndTargetIdentity() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        XCTAssertTrue(store.setModelRouterCustomInstructions("Prefer Claude Opus for execution."))

        let selected = try await viewModel.routeSubagentTargetIfEnabled(
            task: "Implement the parser and tests",
            surface: .general
        )

        XCTAssertNotNil(selected)
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertTrue(requests.allSatisfy { $0.question.instructions.contains("delegated subagent session") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("HIGHEST-PRIORITY USER ROUTING DIRECTIVE:\nPrefer Claude Opus for execution.") })
        XCTAssertTrue(requests.allSatisfy { $0.textContext.contains("Implement the parser and tests") })
        XCTAssertTrue(requests.allSatisfy { $0.question.choices.allSatisfy { !$0.description.isEmpty } })
    }

    func testRoutingFixtureWaitsForDelayedInitialReadiness() async throws {
        let readinessGate = TestReleaseFence(name: "composer initial readiness")
        let backend = StagedCancellationRoutingBackend(readinessGate: readinessGate)
        var fixtureReady = false
        let setupTask = Task { @MainActor in
            _ = try await makeRoutingViewModel(backend: backend)
            fixtureReady = true
        }
        defer {
            readinessGate.release()
            setupTask.cancel()
        }
        guard await readinessGate.waitUntilEntered(timeout: 5) else { return }
        XCTAssertFalse(fixtureReady, "Fixture must not permit routing before readiness publication")
        readinessGate.release()
        try await AsyncTestWait.waitUntil("composer fixture ready after publication", timeout: 5) {
            fixtureReady
        }
        try await setupTask.value
        let requestCount = await backend.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    func testCancellationAfterModelSelectionDoesNotStartEffortRouting() async throws {
        let backend = StagedCancellationRoutingBackend()
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        var routingResult: Result<AgentRoutingExecutableTarget?, Error>?
        let routingTask = Task { @MainActor in
            do {
                let target = try await viewModel.routeSubagentTargetIfEnabled(
                    task: "Review the concurrency boundary",
                    surface: .general
                )
                routingResult = .success(target)
            } catch {
                routingResult = .failure(error)
            }
        }
        defer {
            routingTask.cancel()
            Task { await backend.cancelPendingStage() }
        }
        try await AsyncTestWait.waitUntil("cancellation test model stage started", timeout: 5) {
            await backend.requestCount == 1
        }

        routingTask.cancel()
        await backend.completeFirstStageSelection()

        try await AsyncTestWait.waitUntil("cancelled routing task completed", timeout: 5) {
            routingResult != nil
        }
        do {
            _ = try XCTUnwrap(routingResult).get()
            XCTFail("Cancelled routing must not produce a target")
        } catch AgentModeViewModel.GlobalModelRoutingError.cancelled {
            // Expected.
        }
        let requestCount = await backend.requestCount
        XCTAssertEqual(requestCount, 1)
    }

    func testNewDestinationOwnsVisibleCancelAndRejectsSecondSubmit() async throws {
        let backend = SuspendedComposerRoutingBackend()
        let (viewModel, _) = try await makeRoutingViewModel(backend: backend)
        addTeardownBlock { await backend.completeLateSelection() }
        let sourceTabID = UUID()
        let destinationTabID = UUID()
        viewModel.test_setCurrentTabIDOverride(sourceTabID)
        let sourceSession = viewModel.session(for: sourceTabID)
        let claim = try routingClaim(viewModel: viewModel, session: sourceSession, text: "Route this task")
        // Production creation returns an already-bound destination. Keep this routing-only fake
        // on that contract rather than waiting forever for a request its unbound writer refuses.
        let destinationSession = viewModel.session(for: destinationTabID)
        try installRestoredRoutingWriter(viewModel: viewModel, session: destinationSession)
        let secondTarget = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: destinationTabID, session: destinationSession))

        let execution = Task { @MainActor in
            await viewModel.executeComposerSubmitAttempt(
                text: "Route this task",
                claim: claim,
                createAndActivateSessionTab: {
                    viewModel.test_setCurrentTabIDOverride(destinationTabID)
                    return destinationTabID
                }
            )
        }
        try await AsyncTestWait.waitUntil("bound destination routing started") { await backend.hasStarted }

        XCTAssertTrue(viewModel.makeComposerProps(tabID: destinationTabID).isRoutingFreshTask)
        XCTAssertNil(viewModel.makeComposerSubmitTarget(tabID: destinationTabID, session: destinationSession))
        // A render-time target captured before the alias must also fail at authoritative claim.
        let secondAttempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: secondTarget,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: "second"
        )
        guard case let .rejected(.activeAttemptExists(activeAttemptID)) = viewModel.claimComposerSubmitAttempt(
            secondAttempt,
            requireActiveTabOwnership: false
        ) else {
            return XCTFail("The visible destination must share exact route ownership")
        }
        XCTAssertEqual(activeAttemptID, claim.attempt.id)

        await viewModel.cancelFreshTaskRouting(tabID: destinationTabID)
        guard case .blocked = await execution.value else {
            return XCTFail("Visible destination cancellation must block the pending send")
        }
        XCTAssertFalse(viewModel.makeComposerProps(tabID: destinationTabID).isRoutingFreshTask)
        XCTAssertTrue(sourceSession.items.isEmpty)
        XCTAssertTrue(destinationSession.items.isEmpty)

        await backend.completeLateSelection()
        await Task.yield()
        XCTAssertTrue(sourceSession.items.isEmpty)
        XCTAssertTrue(destinationSession.items.isEmpty)
    }

    func testUsageBalancingRoutesFreshComposerAndSubagentWithoutJev() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        store.setModelRouterEnabled(false)
        store.setModelRouterProvider(nil, scope: .primarySession)
        store.setUsageBalancingEnabled(true)
        XCTAssertTrue(store.setModelRouterCustomInstructions("Prefer Claude for execution"))
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date(), reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.codexExec, 95), (.claudeCode, 10)] {
            let value = try ClaudeAccountUsageMapper.snapshot(data: Data("{\"five_hour\":{\"utilization\":\(used),\"resets_at\":\"\(reset)\"}}".utf8), account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"), observedAt: now)
            advisor.update(value, provider: provider.rawValue)
        }
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let baseline = viewModel.executableTarget(for: session)
        let peer = try XCTUnwrap(viewModel.localUsageDecision(basedOn: baseline, scope: .primarySession, surface: .general))
        XCTAssertEqual(peer.candidate.target.agentRaw, AgentProviderKind.claudeCode.rawValue)
        XCTAssertTrue(viewModel.makeStatusPillsSnapshot().modelRouter.usageBalancing)
        XCTAssertFalse(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
        let subagent = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline)
        XCTAssertEqual(subagent?.agentRaw, AgentProviderKind.claudeCode.rawValue)
        let pinned = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline, allowUsageBalance: false)
        XCTAssertNil(pinned)
        store.setModelRouterEnabled(true) // Configured but unavailable Jev must remain visible in the audit.
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement parser")
        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: "Implement parser", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, .claudeCode)
        let audit = try XCTUnwrap(session.automationTurnAudit.last?.router)
        XCTAssertTrue(audit.configured)
        XCTAssertEqual(audit.decision, .unavailable)
        XCTAssertFalse(audit.judgmentRequested)
        XCTAssertNotNil(audit.usageBalancingReason)
        XCTAssertEqual(audit.usageBalancingProviderRaw, AgentProviderKind.claudeCode.rawValue)
        XCTAssertFalse(AgentTaskRoutingCandidateBuilder.isPaidFast(viewModel.executableTarget(for: session)))
        XCTAssertFalse(viewModel.freshTaskRoutingEligibility(session: session, text: "Follow up"))
        store.setUsageBalancingEnabled(false)
        XCTAssertNil(viewModel.localUsageDecision(basedOn: baseline, scope: .primarySession, surface: .general), "Disabled balancing keeps the starting model")
        let requests = await backend.requests
        XCTAssertTrue(requests.isEmpty, "Independent balancing must not request Jev or require a credential")
    }

    func testUsageBalancingKeepsSavedProviderForPrimaryAndSubagent() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let controller = ComposerRoutingCodexController()
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend, codexController: controller)
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        store.setModelRouterProvider(.codexExec, scope: .subagent)
        store.setUsageBalancingEnabled(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date(), reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.codexExec, 95), (.claudeCode, 10)] {
            let value = try ClaudeAccountUsageMapper.snapshot(data: Data("{\"five_hour\":{\"utilization\":\(used),\"resets_at\":\"\(reset)\"}}".utf8), account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"), observedAt: now)
            advisor.update(value, provider: provider.rawValue)
        }
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        let baseline = viewModel.executableTarget(for: session)
        XCTAssertNil(viewModel.localUsageDecision(basedOn: baseline, scope: .primarySession, surface: .general))
        let child = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline)
        XCTAssertNil(child)
        store.setModelRouterProvider(nil, scope: .subagent)
        let unrestrictedChild = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless, baseline: baseline)
        XCTAssertEqual(unrestrictedChild?.agentRaw, "claudeCode", "Clearing the child preference must not clear the primary preference")
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement parser")
        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: "Implement parser", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(session.selectedAgent, .codexExec)
        XCTAssertNil(session.automationTurnAudit.last?.router.usageBalancingReason)
        try await AsyncTestWait.waitUntil("manual Codex turn dispatched or rejected", timeout: 5) {
            !controller.submittedModels.isEmpty || session.items.contains { $0.kind == .error }
        }
        XCTAssertEqual(controller.submittedModels, ["gpt-6.1-sol"], session.items.map(\.text).joined(separator: "\n"))
        let requests = await backend.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testUsageBalancedAuditCannotDispatchAfterModelOrProviderChange() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        store.setModelRouterEnabled(false)
        store.setModelRouterProvider(nil, scope: .primarySession)
        store.setUsageBalancingEnabled(true)
        store.setAutoEffortEnabled(true)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Implement parser")
        let staleAudit = AgentAutomationTurnAudit.Feature(
            configured: false,
            eligible: true,
            judgmentRequested: false,
            decision: .selected,
            chosenModelRaw: "claude-opus-5-5-high",
            usageBalancingReason: "usage_balance_evenPace",
            usageBalancingProviderRaw: "claudeCode"
        )
        let result = await viewModel.submitUserTurnAfterAutoEffort(text: "Implement parser", claim: claim, session: session, destinationTabID: tabID, routerAudit: staleAudit)
        guard case .blocked = result else { return XCTFail("A changed balancing target must never silently dispatch") }
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(session.automationTurnAudit.isEmpty)
        XCTAssertEqual(session.selectedAgent, .codexExec)
        let baseline = viewModel.executableTarget(for: session)
        session.selectedAgent = .claudeCode
        viewModel.restoreUsageStartingTarget(baseline, on: session)
        XCTAssertEqual(viewModel.executableTarget(for: session), baseline)
    }

    func testLocalInputOnlyComposerClaimGivesRetainedQueuedRowPositiveOrigin() async throws {
        let (viewModel, _) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .abstain))
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        session.installLocalInputSeed(.init())
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "Research only; do not edit.")
        defer { viewModel.releaseComposerSubmitClaim(claim) }
        let result = await viewModel.submitUserTurnAfterAutoEffort(text: "Research only; do not edit.", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
        XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
        // Legacy shared default is deliberately still true for unrelated admission policy. It is
        // not proof of authorship: MCP/API callers never supply the positive composer token.
        XCTAssertEqual(viewModel.submitUserTurn(text: "MCP-origin instruction", tabID: tabID), .submitted)
        XCTAssertNil(session.items.last(where: { $0.kind == .user })?.userInputOrigin)
        session.agentTask?.cancel()
        session.saveDebounceTask?.cancel()
        session.derivedTranscriptRefreshTask?.cancel()
    }

    /// The queued-interrupt settle must outlive reply finalization: when `endActiveAssistantSegment`
    /// runs its flag-only batch after the input settled, the retained record stays offerable.
    func testLocalComposerQueuedInterruptOriginSurvivesReplyFinalizationBatch() async throws {
        let (viewModel, _) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .abstain))
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredRoutingWriter(viewModel: viewModel, session: session)
        session.installLocalInputSeed(.init())
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
        let claim = try routingClaim(viewModel: viewModel, session: session, text: "W1")
        defer { viewModel.releaseComposerSubmitClaim(claim) }
        let result = await viewModel.submitUserTurnAfterAutoEffort(text: "W1", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)

        let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertTrue(session.localInputIndex.records.contains { $0.itemID == composerRow.id })
        let epoch = session.localInputIndex.epoch
        let producedThrough = session.localInputIndex.producedThrough

        // The reply arrives and streams; its finalization touches no tracked membership or content.
        var reply = AgentChatItem.assistant("W1 sent", sequenceIndex: session.nextSequenceIndex)
        reply.isStreaming = true
        session.appendItem(reply)
        viewModel.streamRuntime.endActiveAssistantSegment(session)

        XCTAssertEqual(
            session.localInputIndex.epoch,
            epoch,
            "flag-only reply finalization must not rotate the local-input epoch"
        )
        XCTAssertEqual(session.localInputIndex.producedThrough, producedThrough)
        let snapshot = try XCTUnwrap(session.localInputIndex.snapshot)
        XCTAssertTrue(snapshot.records.contains { $0.itemID == composerRow.id && $0.content?.text != nil })

        session.agentTask?.cancel()
        session.saveDebounceTask?.cancel()
        session.derivedTranscriptRefreshTask?.cancel()
    }

    func testDecisionsAdapterStagesPrimaryAndSubagentThroughSameBackend() async throws {
        for primary in [false, true] {
            let client = ComposerDecisionsClient()
            let credentials = OpenAIDecisionsRouterCredentialService(secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()), decide: { try await client.judge($0, key: $1) })
            let saved = await credentials.validateAndSave("synthetic-test-key", operationID: UUID())
            guard case .saved = saved else { return XCTFail("Synthetic validation failed") }
            let jev = ComposerRoutingBackend(outcome: .selectLast, id: .jev)
            let (viewModel, store) = try await makeRoutingViewModel(backend: OpenAIDecisionsDecisionService(credentialService: credentials), otherBackends: [jev])
            await viewModel.modelRouterRuntime?.reconcileDemand()
            store.setModelRouterCustomInstructions("Prefer reliable choices")
            // This test exercises the two-stage service transaction, not provider ordering.
            // Keep the primary send on the fixture's non-Codex execution path.
            store.setModelRouterProvider(.claudeCode, scope: .primarySession)
            store.setModelRouterProvider(.claudeCode, scope: .subagent)
            await viewModel.modelRouterRuntime?.reconcileDemand()
            let text = "Implement parser and tests"
            if primary {
                let tabID = UUID()
                viewModel.test_setCurrentTabIDOverride(tabID)
                let session = viewModel.session(for: tabID)
                let claim = try routingClaim(viewModel: viewModel, session: session, text: text)
                let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: text, claim: claim, session: session, destinationTabID: tabID)
                XCTAssertEqual(result, .submitted)
            } else {
                let selected = try await viewModel.routeSubagentTargetIfEnabled(task: text, surface: .general)
                XCTAssertNotNil(selected)
            }
            let requests = await client.requests.filter { $0.questions[0].name != "credential_access" }
            XCTAssertEqual(requests.map { $0.questions[0].name }, ["model_route", "effort_route"])
            XCTAssertEqual(requests.first?.input, requests.last?.input)
            XCTAssertTrue(requests.allSatisfy { $0.input == "HIGHEST-PRIORITY USER ROUTING DIRECTIVE:\nPrefer reliable choices\n\nTASK:\n\(text)" })
            let jevRequests = await jev.requests
            XCTAssertTrue(jevRequests.isEmpty)
            await viewModel.modelRouterRuntime?.teardown()
        }
    }

    func testDecisionsStageFallbacksDoNotUseOtherBackendOrInvalidateKey() async throws {
        for failureStage in ["model_route", "effort_route"] {
            let client = ComposerDecisionsClient(failureStage: failureStage)
            let credentials = OpenAIDecisionsRouterCredentialService(secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()), decide: { try await client.judge($0, key: $1) })
            _ = await credentials.validateAndSave("synthetic-test-key", operationID: UUID())
            let before = await credentials.readinessSnapshot()
            let jev = ComposerRoutingBackend(outcome: .selectLast, id: .jev)
            let (viewModel, _) = try await makeRoutingViewModel(backend: OpenAIDecisionsDecisionService(credentialService: credentials), otherBackends: [jev])
            await viewModel.modelRouterRuntime?.reconcileDemand()
            let selected = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .general)
            if failureStage == "model_route" { XCTAssertNil(selected) }
            else { XCTAssertNotNil(selected)
                XCTAssertNil(selected?.reasoningEffortRaw)
            }
            let after = await credentials.readinessSnapshot()
            XCTAssertEqual(after, before)
            let jevRequests = await jev.requests
            XCTAssertTrue(jevRequests.isEmpty)
            await viewModel.modelRouterRuntime?.teardown()
        }
    }

    func testDecisionsRejectedSubmissionRestoresCompleteNormalizedTarget() async throws {
        let client = ComposerDecisionsClient(selectCodexModel: true)
        let credentials = OpenAIDecisionsRouterCredentialService(secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()), decide: { try await client.judge($0, key: $1) })
        _ = await credentials.validateAndSave("synthetic-test-key", operationID: UUID())
        let (viewModel, store) = try await makeRoutingViewModel(backend: OpenAIDecisionsDecisionService(credentialService: credentials))
        store.setModelRouterProvider(.codexExec, scope: .primarySession)
        await viewModel.modelRouterRuntime?.reconcileDemand()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = AgentModel.claudeSonnet.rawValue
        session.selectedReasoningEffortRaw = "high"
        session.acpModelParameterSelections = [
            .init(providerID: .openCode, baseModelRaw: "fixture", kind: .speed, configID: "tier", valueRaw: "fast"),
            .init(providerID: .openCode, baseModelRaw: "fixture", kind: .thinking, configID: "effort", valueRaw: "low")
        ]
        let baseline = AgentRoutingExecutableTarget(agentRaw: session.selectedAgent.rawValue, modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw, modelParameters: session.acpModelParameterSelections)
        let text = "Implement parser and tests"
        let claim = try routingClaim(viewModel: viewModel, session: session, text: text)
        // A local in-process provider-send fence rejects only after routing applies Codex.
        let token = CodexManagedSessionFence.shared.beginLogout()
        defer { CodexManagedSessionFence.shared.finishLogout(token: token, succeeded: false) }
        let result = await viewModel.submitUserTurnAfterFreshTaskRouting(text: text, claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .blocked(message: CodexManagedSessionFence.blockedMessage))
        let restored = AgentRoutingExecutableTarget(agentRaw: session.selectedAgent.rawValue, modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw, modelParameters: session.acpModelParameterSelections)
        XCTAssertEqual(restored, baseline)
        XCTAssertTrue(session.transcript.turns.isEmpty)
        await viewModel.modelRouterRuntime?.teardown()
    }

    func testCancelledEffortAfterUsageBalancingDoesNotReturnFallbackTarget() async throws {
        let backend = ComposerRoutingBackend(outcome: .cancelEffort)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        store.setUsageBalancingEnabled(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.claudeCode, 95), (.codexExec, 10)] {
            let data = try JSONSerialization.data(withJSONObject: ["five_hour": ["utilization": used, "resets_at": reset]])
            let usage = try ClaudeAccountUsageMapper.snapshot(
                data: data,
                account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
                observedAt: now
            )
            advisor.update(usage, provider: provider.rawValue)
        }
        do {
            _ = try await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless)
            XCTFail("Cancellation must not return the usage-balanced model fallback")
        } catch AgentModeViewModel.GlobalModelRoutingError.cancelled {
            // Expected: a cancelled effort stage must not submit the substituted model.
        }
        let requests = await backend.requests
        XCTAssertEqual(requests.map(\.question.name), ["model_route", "effort_route"])
        XCTAssertTrue(
            requests.last?.question.choices.allSatisfy { $0.description.hasPrefix("Provider: codexExec;") } == true,
            "The effort stage must have received the substituted Codex peer"
        )
    }

    func testCriticalUsageOverrideMovesFreshTaskToClaudeWithUnknownCodexAndNoJev() async throws {
        let backend = ComposerRoutingBackend(outcome: .selectLast, readiness: .needsConfiguration(generation: 1, reason: "No key"))
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        store.setModelRouterProvider(nil, scope: .primarySession)
        store.setUsageBalancingEnabled(true)
        store.setUsageBalancingOverride(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(37 * 3600))
        let claude = try ClaudeAccountUsageMapper.snapshot(
            data: JSONSerialization.data(withJSONObject: ["seven_day": ["utilization": 32, "resets_at": reset]]),
            account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
            observedAt: now
        )
        advisor.update(claude, provider: AgentProviderKind.claudeCode.rawValue)
        advisor.update(nil, provider: AgentProviderKind.codexExec.rawValue)
        let session = viewModel.session(for: UUID())
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        let decision = try XCTUnwrap(viewModel.localUsageDecision(basedOn: viewModel.executableTarget(for: session), scope: .primarySession, surface: .general))
        XCTAssertEqual(decision.candidate.target.agentRaw, AgentProviderKind.claudeCode.rawValue)
        XCTAssertEqual(decision.reason, "usage_override_expiring")
        XCTAssertTrue(AgentUsageBalancer.mainSessionPeerClasses.contains(decision.candidate.usagePeerClass ?? ""), "The main session never drops to Haiku or Sonnet")
        let configuration = store.modelRouterConfiguration()
        let models = try AgentTaskRoutingCandidateBuilder().build(allowedProviders: [.claudeCode, .codexExec], availability: viewModel.modelRouterAvailabilityContext)
        let primary = try XCTUnwrap(advisor.routerOverride(candidates: models, configuration: configuration, scope: .primarySession))
        XCTAssertTrue(primary.candidates.allSatisfy {
            $0.target.agentRaw == AgentProviderKind.claudeCode.rawValue && AgentUsageBalancer.mainSessionPeerClasses.contains($0.usagePeerClass ?? "")
        })
        let subagent = try XCTUnwrap(advisor.routerOverride(candidates: models, configuration: configuration, scope: .subagent))
        XCTAssertGreaterThanOrEqual(subagent.candidates.count, primary.candidates.count, "Subagents keep every Claude tier")
        XCTAssertTrue(viewModel.applyRoutingTarget(decision.candidate, to: session))
        let requests = await backend.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testCriticalUsageOverrideNeverOffersTheOtherProviderToJev() async throws {
        let backend = ComposerRoutingBackend(outcome: .cancelEffort)
        let (viewModel, store) = try await makeRoutingViewModel(backend: backend)
        store.setUsageBalancingEnabled(true)
        store.setUsageBalancingOverride(true)
        let advisor = AgentUsageBalancer()
        viewModel.modelRouterRuntime?.usageBalancer = advisor
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
        for (provider, used) in [(AgentProviderKind.codexExec, 95), (.claudeCode, 10)] {
            let data = try JSONSerialization.data(withJSONObject: ["five_hour": ["utilization": used, "resets_at": reset]])
            let usage = try ClaudeAccountUsageMapper.snapshot(
                data: data,
                account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
                observedAt: now
            )
            advisor.update(usage, provider: provider.rawValue)
        }
        _ = try? await viewModel.routeSubagentTargetIfEnabled(task: "Implement parser", surface: .headless)
        let requests = await backend.requests
        XCTAssertFalse(requests.isEmpty)
        XCTAssertTrue(
            requests.flatMap(\.question.choices).allSatisfy { $0.description.hasPrefix("Provider: claudeCode;") },
            "Critical usage must not let Jev pick the other provider"
        )
        store.setUsageBalancingOverride(false)
        XCTAssertFalse(store.modelRouterConfiguration().usageBalancing.overridesRouter)
    }

    func testStaleRouterAndUsagePeerCandidatesCannotMutateSelection() async throws {
        let (viewModel, _) = try await makeRoutingViewModel(backend: ComposerRoutingBackend(outcome: .selectLast))
        let builder = AgentTaskRoutingCandidateBuilder()
        let snapshot = builder.capture(allowedProviders: [.claudeCode, .codexExec], availability: viewModel.modelRouterAvailabilityContext)
        let candidate = try XCTUnwrap(try builder.build(snapshot: snapshot).first)
        XCTAssertTrue(snapshot.contains(candidate.target))
        let session = viewModel.session(for: UUID())
        let before = viewModel.executableTarget(for: session)
        let staleCatalog = RoutingExecutionMetadataSnapshot.Scope(
            surface: snapshot.scope.surface,
            availability: snapshot.scope.availability,
            allowedProviders: snapshot.scope.allowedProviders,
            catalogRevision: snapshot.scope.catalogRevision + "-stale"
        )
        let staleAvailability = RoutingExecutionMetadataSnapshot.Scope(
            surface: snapshot.scope.surface,
            availability: .init(claudeCodeAvailable: false, codexAvailable: false, openCodeAvailable: false),
            allowedProviders: snapshot.scope.allowedProviders,
            catalogRevision: snapshot.scope.catalogRevision
        )
        for (scope, profile) in [(staleCatalog, candidate.profileIdentity), (staleAvailability, candidate.profileIdentity), (snapshot.scope, "stale-profile")] {
            let stale = AgentTaskRoutingCandidateBuilder.Candidate(
                opaqueKey: candidate.opaqueKey,
                utilityTier: candidate.utilityTier,
                target: candidate.target,
                descriptor: candidate.descriptor,
                snapshotScope: scope,
                profileIdentity: profile,
                usagePeerClass: candidate.usagePeerClass,
                usageModelAliases: candidate.usageModelAliases
            )
            XCTAssertFalse(viewModel.applyRoutingTarget(stale, to: session))
            XCTAssertEqual(viewModel.executableTarget(for: session), before)
        }
    }

    private func makeRoutingViewModel(
        backend: any DecisionService,
        otherBackends: [any DecisionService] = [],
        codexController: (any CodexSessionControlling)? = nil
    ) async throws -> (AgentModeViewModel, GlobalSettingsStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "AgentComposer.router.\(UUID())"))
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        store.enableModelRouterWithCurrentPolicy(
            backendID: backend.id,
            roles: Set(AgentModelCatalog.TaskLabelKind.allCases),
            providers: [.claudeCode, .codexExec]
        )
        // Keep ordinary submissions on the fixture's non-Codex execution path;
        // tests covering a Codex preference supply a recording controller explicitly.
        store.setModelRouterProvider(.claudeCode, scope: .primarySession)
        let runtime = try AgentTaskRouterRuntime(registrations: [.init(service: backend)] + otherBackends.map { .init(service: $0) }, demandSource: store)
        addTeardownBlock { await runtime.teardown() }
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                if let codexController { return codexController }
                preconditionFailure("Routing transaction test must not start Codex")
            },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") }
        )
        addTeardownBlock { @MainActor in
            for session in viewModel.sessions.values {
                await viewModel.test_codexCoordinator.shutdownCodexSession(session)
                session.saveDebounceTask?.cancel()
            }
        }
        viewModel.modelRouterSettingsStore = store
        viewModel.modelRouterRuntime = runtime
        await runtime.reconcileDemand()
        try await AsyncTestWait.waitUntil("composer fake router initial readiness", timeout: 5) {
            runtime.backendReadiness(backend.id) != nil
        }
        return (viewModel, store)
    }

    /// These isolated routing fixtures have no workspace manager. Give their restored payload
    /// a real workspace-qualified runtime binding rather than admitting an unscoped presenter.
    private func installRestoredRoutingWriter(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession
    ) throws {
        let sessionID = UUID()
        XCTAssertNil(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: session))
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let command = try XCTUnwrap(viewModel.runtimeCommand(sessionID: sessionID))
        XCTAssertTrue(command.writer.session === session)
        XCTAssertTrue(command.isCurrent)
    }

    private func routingClaim(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession,
        text: String
    ) throws -> AgentModeViewModel.AgentComposerSubmitClaim {
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text
        )
        guard case let .claimed(claim) = viewModel.claimComposerSubmitAttempt(
            attempt,
            requireActiveTabOwnership: false
        ) else {
            throw NSError(domain: "AgentComposerSubmissionAttemptTests", code: 1)
        }
        return claim
    }
}

/// Synthetic typed fixtures follow contract record Response mapping and acceptance.
private actor ComposerDecisionsClient {
    private(set) var requests: [OpenAIDecisionsWireRequest] = []
    private let failureStage: String?
    private let selectCodexModel: Bool
    init(failureStage: String? = nil, selectCodexModel: Bool = false) {
        self.failureStage = failureStage
        self.selectCodexModel = selectCodexModel
    }

    func judge(_ request: OpenAIDecisionsWireRequest, key: String) throws -> OpenAIDecisionsWireResponse {
        requests.append(request)
        let question = request.questions[0]
        if question.name == failureStage { throw OpenAIDecisionsRoutingClientError.policyUnavailable }
        let selected = if selectCodexModel, question.name == "model_route" {
            try XCTUnwrap(
                question.choices.first { $0.description?.hasPrefix("Provider: \(AgentProviderKind.codexExec.rawValue);") == true },
                "Router must offer an executable Codex model"
            ).value
        } else {
            question.choices.last!.value
        }
        return .init(model: OpenAIDecisionsRouterCredentialService.pinnedModel, answers: [.choice(name: question.name, choice: selected, probabilities: question.choices.map { .init(value: $0.value, probability: $0.value == selected ? 1 : 0) }, confidence: 1)], usage: .init(inputTokens: 10, inputTokensDetails: .init(cachedTokens: 0, cacheWriteTokens: 0), outputTokens: 0, outputTokensDetails: .init(reasoningTokens: 0), totalTokens: 10))
    }
}

private actor ComposerRoutingBackend: DecisionService {
    enum Outcome { case selectLast, preferClaude, abstain, abstainEffort, cancelEffort, lowConfidenceLast }
    nonisolated let id: DecisionServiceID
    nonisolated let displayName: String
    nonisolated let capabilities = DecisionServiceCapabilities.routerTest
    let outcome: Outcome
    let readiness: DecisionReadiness
    private(set) var lastRequest: FiniteChoiceDecisionRequest?
    private(set) var requests: [FiniteChoiceDecisionRequest] = []

    init(
        outcome: Outcome,
        readiness: DecisionReadiness = .ready(generation: 1, policyVersion: "fake-v1"),
        id: DecisionServiceID = .init(rawValue: "composer-fake"),
        displayName: String = "Composer fake"
    ) {
        self.id = id
        self.displayName = displayName
        self.outcome = outcome
        self.readiness = readiness
    }

    func readinessSnapshot() -> DecisionReadiness {
        readiness
    }

    func decide(_ request: FiniteChoiceDecisionRequest) -> DecisionOutcome {
        lastRequest = request
        requests.append(request)
        return switch outcome {
        case .selectLast:
            .selected(opaqueKey: request.question.choices[request.question.choices.count - 1].opaqueKey, evidence: nil)
        case .preferClaude:
            .selected(opaqueKey: request.question.choices.first {
                $0.description.hasPrefix("Provider: claudeCode;")
            }?.opaqueKey ?? request.question.choices.last!.opaqueKey, evidence: nil)
        case .abstain:
            .abstained(reasonCode: "ambiguous", evidence: nil)
        case .lowConfidenceLast:
            .selected(
                opaqueKey: request.question.choices[request.question.choices.count - 1].opaqueKey,
                evidence: .init(
                    acceptancePolicyVersion: "fake-v1", confidence: 0.2, scores: nil, scoreSemantics: nil,
                    probabilities: nil, probabilitySemantics: nil, usage: nil
                )
            )
        case .cancelEffort:
            request.question.name == "effort_route"
                ? .cancelled
                : .selected(opaqueKey: request.question.choices.first {
                    $0.description.contains("model: claude-opus-")
                }?.opaqueKey ?? "missing-claude-opus-fixture", evidence: nil)
        case .abstainEffort:
            request.question.name == "effort_route"
                ? .abstained(reasonCode: "ambiguous effort", evidence: nil)
                : .selected(opaqueKey: request.question.choices[request.question.choices.count - 1].opaqueKey, evidence: nil)
        }
    }
}

private final class ComposerRoutingCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var models: [String?] = []
    private var active = false
    private let stream = AsyncStream<CodexNativeSessionController.Event>.makeStream()
    var hasActiveThread: Bool {
        lock.withLock { active }
    }

    var events: AsyncStream<CodexNativeSessionController.Event> {
        stream.stream
    }

    var submittedModels: [String?] {
        lock.withLock { models }
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        lock.withLock { active = true }
        return .init(conversationID: "scope-preference-test", rolloutPath: nil, model: model, reasoningEffort: reasoningEffort)
    }

    func startUserTurn(
        text _: String,
        attachments _: [AgentFileAttachment],
        model: String?,
        reasoningEffort _: String?,
        serviceTier _: String?
    ) async throws -> CodexTurnStartReceipt {
        lock.withLock { models.append(model) }
        return CodexTurnStartReceipt(provisionalSubmissionID: "scope-preference-test")
    }

    func shutdown() async {
        lock.withLock { active = false }
        stream.continuation.finish()
    }
}

private actor SuspendedComposerRoutingBackend: DecisionService {
    nonisolated let id = DecisionServiceID(rawValue: "composer-suspended")
    nonisolated let displayName = "Composer suspended"
    nonisolated let capabilities = DecisionServiceCapabilities.routerTest
    private var request: FiniteChoiceDecisionRequest?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var completion: CheckedContinuation<DecisionOutcome, Never>?
    var hasStarted: Bool {
        request != nil
    }

    func readinessSnapshot() -> DecisionReadiness {
        .ready(generation: 1, policyVersion: "fake-v1")
    }

    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome {
        self.request = request
        startedWaiters.forEach { $0.resume() }
        startedWaiters.removeAll()
        return await withCheckedContinuation { completion = $0 }
    }

    func waitUntilStarted() async {
        if request != nil {
            return
        }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func completeLateSelection() {
        guard let key = request?.question.choices.first?.opaqueKey else { return }
        completion?.resume(returning: .selected(opaqueKey: key, evidence: nil))
        completion = nil
    }
}

private actor StagedCancellationRoutingBackend: DecisionService {
    nonisolated let id = DecisionServiceID(rawValue: "staged-cancellation")
    nonisolated let displayName = "Staged cancellation"
    nonisolated let capabilities = DecisionServiceCapabilities.routerTest
    private(set) var requestCount = 0
    private var firstRequest: FiniteChoiceDecisionRequest?
    private var firstStageCompletion: CheckedContinuation<DecisionOutcome, Never>?
    private var isClosed = false
    private let readinessGate: TestReleaseFence?

    init(readinessGate: TestReleaseFence? = nil) {
        self.readinessGate = readinessGate
    }

    func readinessSnapshot() async -> DecisionReadiness {
        await readinessGate?.enterAndWait()
        return .ready(generation: 1, policyVersion: "fake-v1")
    }

    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome {
        requestCount += 1
        guard requestCount == 1, !isClosed else { return .cancelled }
        firstRequest = request
        return await withCheckedContinuation { firstStageCompletion = $0 }
    }

    func cancelPendingStage() {
        isClosed = true
        firstStageCompletion?.resume(returning: .cancelled)
        firstStageCompletion = nil
    }

    func completeFirstStageSelection() {
        guard let key = firstRequest?.question.choices.last?.opaqueKey else { return }
        firstStageCompletion?.resume(returning: .selected(opaqueKey: key, evidence: nil))
        firstStageCompletion = nil
    }
}

private extension DecisionServiceCapabilities {
    static let routerTest = Self(
        contextKinds: [.text],
        finiteChoice: .init(
            minimumChoices: 2, maximumChoices: 12, maximumContextBytes: 24 * 1024,
            maximumInstructionsBytes: 16 * 1024, maximumChoiceDescriptionBytes: 8 * 1024,
            maximumAggregateBytes: 128 * 1024
        ),
        evidence: .init(confidence: true, probabilityDistribution: true, usage: true)
    )
}

// MARK: - Slash-command composer suggestions

@MainActor
final class AgentSlashCommandSuggestionsTests: XCTestCase {
    func testClaudeCompactIsDiscoverableAndPrefixFiltered() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode

        let fresh = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertFalse(fresh.contains { $0.relativePath == "compact" })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "   "
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)
        let emptyConversation = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertTrue(emptyConversation.isEmpty)
        session.providerSessionID = "restored-conversation"
        let all = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertEqual(all.first?.relativePath, "compact")
        let filtered = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertEqual(filtered.first?.displayName, "/compact")
        let unrelated = await viewModel.slashSkillSuggestions(for: "zz-no-command")
        XCTAssertFalse(unrelated.contains { $0.relativePath == "compact" })
        let explicitSkill = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertFalse(explicitSkill.contains { $0.subtitle == "Compact Claude Code conversation context" })
    }

    func testClaudeBuiltinDoesNotLeakIntoOtherProviderMenus() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        for provider: AgentProviderKind in [.codexExec, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .cursor, .openCode, .grokBuild, .devin, .antigravity] {
            viewModel.selectedAgent = provider
            let suggestions = await viewModel.slashSkillSuggestions(for: "comp")
            XCTAssertFalse(suggestions.contains { $0.subtitle == "Compact Claude Code conversation context" }, provider.rawValue)
        }
    }

    func testActiveClaudeRuntimeCommandsReachMenuButNotOtherProviders() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "restored-conversation"
        session.claudeController = SlashSuggestionRuntime()
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let claude = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(claude.map(\.relativePath), ["context"])
        session.selectedAgent = .cursor
        let cursor = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertFalse(cursor.contains { $0.relativePath == "context" })
    }

    func testSuspendedRuntimeLookupCannotPublishAfterProviderSwitch() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let started = expectation(description: "runtime command lookup started")
        let runtime = SlashSuggestionRuntime(holdLookup: true, onLookup: { started.fulfill() })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.claudeController = runtime
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let pending = Task { await viewModel.slashSkillSuggestions(for: "context") }
        await fulfillment(of: [started], timeout: 2)
        session.selectedAgent = .cursor
        await runtime.releaseLookup()
        let stale = await pending.value
        XCTAssertTrue(stale.isEmpty)
    }

    func testAdvertisedCommandsAreMergedAndDeduplicatedWithCompactFallback() {
        let commands: [NativeAgentRuntimeSlashCommand] = [
            .init(name: "context", description: "Show context", argumentHint: "[detail]"),
            .init(name: "compact", description: "Provider compact", argumentHint: ""),
            .init(name: "CONTEXT", description: "Duplicate", argumentHint: "")
        ]
        let all = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: commands, canCompact: true)
        XCTAssertEqual(all.map(\.relativePath), ["compact", "context"])
        XCTAssertEqual(all.last?.subtitle, "Show context — [detail]")
        let filtered = AgentModeViewModel.claudeSlashCommandSuggestions(for: " CON ", runtimeCommands: commands, canCompact: true)
        XCTAssertEqual(filtered.map(\.relativePath), ["context"])
    }

    func testExactAdvertisedCommandSurvivesSuggestionLimit() {
        var commands = (0 ..< 80).map {
            NativeAgentRuntimeSlashCommand(name: "context-\($0)", description: "Related command", argumentHint: "")
        }
        commands.append(.init(name: "context", description: "Exact command", argumentHint: ""))
        let native = AgentModeViewModel.claudeSlashCommandSuggestions(for: "context", runtimeCommands: commands, canCompact: true)
        let suggestions = AgentModeViewModel.mergeClaudeSlashSuggestions(native: native, skills: [], query: "context")
        XCTAssertEqual(suggestions.count, 6)
        XCTAssertEqual(suggestions.first?.relativePath, "context")
        XCTAssertEqual(suggestions.count(where: { $0.relativePath == "context" }), 1)
    }

    func testCompactSkillCollisionKeepsNativeCommandAndExplicitSkillSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let commands = root.appendingPathComponent(".claude/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try "Local compact instructions".write(to: commands.appendingPathComponent("compact.md"), atomically: true, encoding: .utf8)
        try "---\ndescription: Local context skill\n---\nLocal context instructions".write(to: commands.appendingPathComponent("context.md"), atomically: true, encoding: .utf8)
        let catalog = AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home"))
        let viewModel = makeViewModel(root: root, catalog: catalog)
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "restored-conversation"
        session.claudeController = SlashSuggestionRuntime()
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let suggestions = await viewModel.slashSkillSuggestions(for: "compact")
        XCTAssertEqual(suggestions.map(\.relativePath), ["compact", "skill:compact"])
        XCTAssertTrue(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .claudeCode).isEmpty)
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/skill:compact", agentKind: .claudeCode).first?.definition.name, "compact")
        let explicit = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertEqual(explicit.map(\.relativePath), ["skill:compact"])
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .cursor).first?.definition.name, "compact")
        // Deliberate compatibility policy: a local skill shadows even an advertised
        // non-compact built-in. The displayed local row must match actual expansion.
        let context = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(context.map(\.relativePath), ["context"])
        XCTAssertEqual(context.first?.subtitle, "Local context skill")
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/context", agentKind: .claudeCode).first?.definition.name, "context")
        XCTAssertFalse(context.first?.submitsOnExactEnter ?? true)
        session.selectedAgent = .cursor
        XCTAssertTrue(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .claudeCode).isEmpty)
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .cursor).first?.definition.name, "compact")
    }

    func testLargeRuntimeMenuRetainsLocalSkillAfterDeduplication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let commands = root.appendingPathComponent(".claude/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try "---\ndescription: Local review skill\n---\nReview instructions".write(to: commands.appendingPathComponent("review-local.md"), atomically: true, encoding: .utf8)
        var runtimeCommands = (0 ..< 9).map {
            NativeAgentRuntimeSlashCommand(name: "review-\($0)", description: "Runtime review", argumentHint: "", builtin: true)
        }
        runtimeCommands.append(.init(name: "review-local", description: "Runtime duplicate", argumentHint: ""))
        let viewModel = makeViewModel(root: root, catalog: AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home")))
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "existing-conversation"
        session.claudeController = SlashSuggestionRuntime(commands: runtimeCommands)
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let suggestions = await viewModel.slashSkillSuggestions(for: "review")
        XCTAssertEqual(suggestions.count, 6)
        XCTAssertEqual(Set(suggestions.map(\.relativePath)).count, 6)
        XCTAssertEqual(suggestions.count(where: { $0.relativePath == "review-local" }), 1)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review-local" }?.subtitle, "Local review skill")
    }

    func testRuntimeBuiltinMarkerAndArgumentHintsControlExactEnterPolicy() {
        let snapshot = ClaudeNativeProcessSessionController.parseInitializeResponseSnapshot(from: ["commands": [
            ["name": "context", "description": "Context", "argumentHint": "", "builtin": true],
            ["name": "review", "description": "Review", "argumentHint": "<file>", "builtin": true],
            ["name": "review-skill", "description": "Skill", "argumentHint": ""],
            ["name": "compact", "description": "Compact", "argumentHint": "", "builtin": true]
        ]])
        let suggestions = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: snapshot.commands, canCompact: false)
        XCTAssertEqual(suggestions.first { $0.relativePath == "context" }?.submitsOnExactEnter, true)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review" }?.submitsOnExactEnter, false)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review-skill" }?.submitsOnExactEnter, false)
        XCTAssertFalse(suggestions.contains { $0.relativePath == "compact" })
        let compactWithHint = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: [
            .init(name: "compact", description: "Compact", argumentHint: "[instructions]", builtin: true)
        ], canCompact: true)
        XCTAssertEqual(compactWithHint.first?.submitsOnExactEnter, false)
    }

    private func makeViewModel(root: URL? = nil, catalog: AgentSkillCatalog? = nil) -> AgentModeViewModel {
        AgentModeViewModel(
            testWorkspacePath: root?.path,
            skillCatalog: catalog,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Slash suggestions must not start Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "slash suggestions test") }
        )
    }
}

/// Command discovery is a cached runtime read, not a provider launch or model turn.
private actor SlashSuggestionRuntime: NativeAgentRuntimeControlling {
    var hasActiveSession = true
    var hasTurnInFlight = false
    var events: AsyncStream<NativeAgentRuntimeEvent> {
        AsyncStream { $0.finish() }
    }

    private let commands: [NativeAgentRuntimeSlashCommand]
    private let holdLookup: Bool
    private let onLookup: (@Sendable () -> Void)?
    private var lookupContinuation: CheckedContinuation<Void, Never>?
    private var lookupReleased = false

    init(
        commands: [NativeAgentRuntimeSlashCommand] = [.init(name: "context", description: "Show runtime context", argumentHint: "", builtin: true)],
        holdLookup: Bool = false,
        onLookup: (@Sendable () -> Void)? = nil
    ) {
        self.commands = commands
        self.holdLookup = holdLookup
        self.onLookup = onLookup
    }

    func availableSlashCommands() async -> [NativeAgentRuntimeSlashCommand] {
        onLookup?()
        if holdLookup, !lookupReleased {
            await withCheckedContinuation { lookupContinuation = $0 }
        }
        return commands
    }

    func releaseLookup() {
        lookupReleased = true
        lookupContinuation?.resume()
        lookupContinuation = nil
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}
    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        .init(sessionID: "slash-test")
    }

    func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) {}
    func shutdown() {
        hasActiveSession = false
    }

    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) {}

    func startOrResume(existingSessionID: String?, model: String?, effortLevel: NativeAgentRuntimeEffortLevel?, systemPromptOverride: String?) -> NativeAgentRuntimeSessionRef {
        preconditionFailure("Slash suggestions must not start a provider")
    }

    func sendUserMessage(_ text: String) -> UUID {
        preconditionFailure("Slash suggestions must not send provider messages")
    }

    func interruptTurn(reason: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }
}

// MARK: - Auto Workflow regressions

@MainActor
final class AutoWorkflowSubmissionTests: XCTestCase {
    func testRealComposerNewDestinationPathJudgesExactlyOnce() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        // Use configured creation, not a restored empty transcript posing as a fresh destination.
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: fixture.session.tabID, name: "Workflow creation")
        await manager.awaitInitialized()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WorkflowFirstSend-\(UUID())")
        let root = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var workspace = try XCTUnwrap(manager.activeWorkspace)
        workspace.ephemeralFlag = false
        workspace.customStoragePath = root
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        manager.promptViewModel.loadComposeTabsFromWorkspace(workspace)
        vm.promptManager = manager.promptViewModel
        let api = try XCTUnwrap(manager.promptViewModel.apiSettingsViewModel)
        api.isClaudeCodeConnected = true
        addTeardownBlock { @MainActor in
            await vm.test_retireAndCancelFixture()
            manager.prepareForWindowClose()
            try? FileManager.default.removeItem(at: directory)
        }
        var destination: AgentModeViewModel.TabSession?
        let result = await vm.executeComposerSubmitAttempt(text: Self.text, claim: fixture.claim) {
            guard let id = await vm.createAndActivateSessionTab() else { return nil }
            api.isClaudeCodeConnected = true
            XCTAssertTrue(vm.agentAvailabilityContext.claudeCodeAvailable)
            vm.test_setCurrentTabIDOverride(id)
            destination = vm.sessions[id]
            return id
        }
        XCTAssertEqual(result, .submitted)
        let requests = await fixture.backend.requests
        XCTAssertEqual(requests.count(where: { $0.consumerID == .autoWorkflow }), 1)
        let created = try XCTUnwrap(destination)
        XCTAssertNotNil(created.persistentSessionBindingIdentity)
        let item = try XCTUnwrap(created.items.first { $0.kind == .user })
        XCTAssertEqual(item.workflow?.builtInWorkflow, .review)
        XCTAssertNil(created.selectedWorkflow)
    }

    func testUnavailableWorkflowPreservesManualSelectionAndDraft() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        vm.test_autoWorkflowCatalog = nil
        fixture.session.selectedWorkflow = AgentWorkflow.review.definition
        let network = ServerNetworkManager.shared
        let previous = network.toolsGloballyEnabled
        let hidden = AgentWorkflowStore.shared.hiddenBuiltInIDs
        let featured = AgentWorkflowStore.shared.featuredWorkflowIDs
        await network.setEnabled(false)
        let result = vm.submitUserTurn(text: Self.text, tabID: fixture.session.tabID)
        XCTAssertEqual(result, .blocked(message: AgentWorkflowAvailability.Reason.mcpDisabled.message))
        XCTAssertEqual(fixture.session.selectedWorkflow, AgentWorkflow.review.definition)
        XCTAssertEqual(fixture.session.draftText, Self.text)
        XCTAssertTrue(vm.autoWorkflowCatalog().allSatisfy(\.isCustom))
        XCTAssertTrue(fixture.session.items.isEmpty)
        await network.setEnabled(previous)
        fixture.session.selectedWorkflow = nil
        XCTAssertEqual(vm.submitUserTurn(text: Self.text, tabID: fixture.session.tabID), .submitted)
        XCTAssertEqual(AgentWorkflowStore.shared.hiddenBuiltInIDs, hidden)
        XCTAssertEqual(AgentWorkflowStore.shared.featuredWorkflowIDs, featured)
    }

    func testWorkflowAvailabilityUsesTargetLineageAndRoleToolPolicy() {
        func availability(_ role: AgentModelCatalog.TaskLabelKind?, parented: Bool, controlled: Bool) -> AgentWorkflowAvailability {
            .evaluate(
                .refactor,
                routeToolSupport: .unrestricted,
                sessionPolicy: .init(taskLabelKind: role, isParented: parented, isMCPControlled: controlled),
                disabledToolNames: [],
                isMCPEnabled: true
            )
        }
        XCTAssertEqual(availability(nil, parented: true, controlled: true), .unavailable(.missingRouteCapabilities(["agent_run"])))
        for role in [AgentModelCatalog.TaskLabelKind.pair, .engineer, .design] {
            XCTAssertEqual(availability(role, parented: false, controlled: false), .unavailable(.missingRouteCapabilities(["agent_run"])))
            XCTAssertEqual(availability(role, parented: false, controlled: true), .available)
        }
        XCTAssertEqual(availability(nil, parented: false, controlled: false), .available)
        if case .available = availability(.explore, parented: false, controlled: true) { XCTFail("Explore has no external-control exception") }
    }

    func testIndependentWorkflowPromptsKeepFileHousekeepingWithoutSessionManagement() {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        for workflow in AgentWorkflow.allCases {
            let rendered = workflow.definition.wrapUserText("Task", housekeeping: support.workflowHousekeeping(enabled: true))
            XCTAssertFalse(rendered.contains("cleanup_sessions"), workflow.rawValue)
            XCTAssertFalse(rendered.contains("agent_manage list_sessions"), workflow.rawValue)
            if [.deepPlan, .orchestrate, .optimize].contains(workflow) {
                XCTAssertTrue(rendered.contains("file_actions.delete"), workflow.rawValue)
                XCTAssertTrue(workflow.definition.wrapUserText("Task").contains("cleanup_sessions"))
            }
            if workflow == .investigate {
                XCTAssertTrue(rendered.contains("if its route offers `agent_explore`. Otherwise it performs those checks itself."))
            }
            if workflow == .optimize {
                XCTAssertFalse(rendered.contains("Same session-cleanup hygiene as Phase 3."))
                XCTAssertTrue(workflow.definition.wrapUserText("Task").contains("Same session-cleanup hygiene as Phase 3."))
            }
        }
    }

    func testWorkflowAvailabilityUsesDeclaredCapabilities() {
        let expected: [AgentWorkflow: [AgentWorkflow.Requirement]] = [
            .deepPlan: [.contextBuilder([.plan], export: true), .fileActions(["create", "delete"]), .agentRun(["start", "wait"]), .askUser, .readFile],
            .investigate: [.contextBuilder([.question]), .askOracle, .agentRun(["start", "wait"]), .manageSelection(["add", "remove"])],
            .refactor: [.contextBuilder([.review, .plan], export: true), .agentRun(["start", "wait", "steer"]), .readFile],
            .review: [.contextBuilder([.review]), .git(["status", "log", "diff"])],
            .build: [.contextBuilder([.plan]), .fileTree, .applyEdits],
            .orchestrate: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .agentManage(["list_agents"]), .applyEdits],
            .optimize: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .manageSelection(["set"]), .askOracle],
            .oracleExport: [.contextBuilder([.clarify]), .prompt(["export"])]
        ]
        for (workflow, tools): (AgentWorkflow, [String]) in [
            (.build, ["apply_edits"]), (.orchestrate, ["apply_edits"]), (.investigate, ["manage_selection"]), (.refactor, ["read_file"]), (.optimize, ["manage_selection", "ask_oracle", "agent_run"])
        ] {
            for tool in tools {
                XCTAssertEqual(AgentWorkflowAvailability.evaluate(
                    workflow,
                    routeToolSupport: .unrestricted,
                    disabledToolNames: [tool],
                    isMCPEnabled: true
                ), .unavailable(.disabledTools([tool])))
            }
        }
        for (workflow, operation): (AgentWorkflow, String) in [(.investigate, "add"), (.investigate, "remove"), (.optimize, "set"), (.optimize, "steer")] {
            let tool = operation == "steer" ? "agent_run" : "manage_selection"
            let support = MCPRouteToolSupport.restricted(
                supportedToolNames: Set(workflow.requirements.map(\.toolName)),
                projections: [tool: .init(operations: Set(["start", "wait", "steer", "add", "remove", "set"]).subtracting([operation]))],
                contextBuilderCapabilities: .init(responseTypes: [.question, .plan], supportsExport: true)
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(workflow, routeToolSupport: support, disabledToolNames: [], isMCPEnabled: true),
                .unavailable(.missingRouteCapabilities([tool]))
            )
        }
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        for builtin in AgentWorkflow.allCases {
            XCTAssertEqual(builtin.requirements, expected[builtin])
            XCTAssertEqual(AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: .unrestricted, disabledToolNames: [], isMCPEnabled: true), .available)
            let missingPrompt = AgentWorkflowAvailability.unavailable(.missingRouteCapabilities(["prompt"]))
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: support, disabledToolNames: [], isMCPEnabled: true),
                builtin == .oracleExport ? missingPrompt : .available
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: support, disabledToolNames: ["context_builder"], isMCPEnabled: true),
                builtin == .oracleExport ? missingPrompt : .unavailable(.disabledTools(["context_builder"]))
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: .unrestricted, disabledToolNames: ["context_builder"], isMCPEnabled: true),
                .unavailable(.disabledTools(["context_builder"]))
            )
        }
        let custom = AgentWorkflowDefinition(customID: UUID(), displayName: "custom", template: "Use context_builder and ask_oracle")
        let list = AgentManageMCPToolService.listWorkflows([AgentWorkflow.oracleExport.definition, custom], routeToolSupport: support, disabledToolNames: [])
        XCTAssertEqual(list.objectValue?["workflows"]?.arrayValue, [.object([
            "id": .string(custom.id), "name": .string(custom.displayName), "source": .string("custom"),
            "icon": .string(custom.iconName), "description": .null, "tooltip": .null
        ])])
        XCTAssertEqual(AgentWorkflowAvailability.evaluate(custom.builtInWorkflow, routeToolSupport: .none, disabledToolNames: ["ask_oracle"], isMCPEnabled: false), .available)
    }

    func testWorkflowHousekeepingRespectsPreferenceAndIndividualCapabilities() {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport.workflowHousekeeping(enabled: true)
        let hosted = AgentWorkflow.orchestrate.definition.wrapUserText("Task", housekeeping: support)
        XCTAssertFalse(hosted.contains("agent_manage list_sessions"))
        XCTAssertFalse(hosted.contains("cleanup_sessions"))
        XCTAssertTrue(hosted.contains("file_actions.delete"))
        XCTAssertTrue(hosted.contains("do not replay the mutation"))

        for enabled in [false, true] {
            for sessions in [false, true] {
                for files in [false, true] {
                    for id: RepoPromptWorkflowID in [.orchestrate, .optimize] {
                        let text = RepoPromptWorkflowPrompts.render(
                            id: id,
                            variant: .agent,
                            housekeeping: .init(enabled: enabled, sessionCleanupAvailable: sessions, fileDeletionAvailable: files)
                        )
                        XCTAssertEqual(text.contains("Before a paid agent or Oracle call"), enabled)
                        XCTAssertEqual(text.contains("do not replay the mutation"), enabled)
                        XCTAssertEqual(text.contains("stop retrying"), enabled)
                        XCTAssertEqual(text.contains("agent_manage list_sessions"), enabled && sessions)
                        XCTAssertEqual(text.contains("cleanup_sessions"), enabled && sessions)
                        XCTAssertEqual(text.contains("file_actions.delete"), enabled && files)
                    }
                }
            }
        }
    }

    func testChosenWorkflowReachesSubmissionWithoutChangingManualSelection() async throws {
        let fixture = try await makeFixture()
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertEqual(selection?.workflow, AgentWorkflow.review.definition)
        XCTAssertNil(fixture.session.selectedWorkflow)
        let result = await fixture.viewModel.submitUserTurnAfterFreshTaskRouting(
            text: Self.text, claim: fixture.claim, session: fixture.session,
            destinationTabID: fixture.session.tabID, autoWorkflow: selection
        )
        XCTAssertEqual(result, .submitted)
        let item = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(item.workflow?.builtInWorkflow, .review)
        XCTAssertEqual(item.text, Self.text)
        XCTAssertNil(fixture.session.selectedWorkflow)
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: "Follow up"))
        _ = await fixture.viewModel.chooseAutoWorkflow(text: "Follow up", claim: fixture.claim, session: fixture.session)
        let requests = await fixture.backend.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testNoneAndFailureSendNormally() async throws {
        for outcome in [WorkflowTestBackend.Choice.none, .failure] {
            let fixture = try await makeFixture(choice: outcome)
            let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
            XCTAssertNil(selection)
            let result = await fixture.viewModel.submitUserTurnAfterFreshTaskRouting(
                text: Self.text, claim: fixture.claim, session: fixture.session,
                destinationTabID: fixture.session.tabID, autoWorkflow: selection
            )
            XCTAssertEqual(result, .submitted)
            let item = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
            XCTAssertNil(item.workflow)
            XCTAssertEqual(item.text, Self.text)
        }
    }

    func testDisabledManualResumedSlashAndMCPInputsNeverJudge() async throws {
        let fixture = try await makeFixture()
        fixture.store.setAutoWorkflowEnabled(false)
        let disabled = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertNil(disabled)
        fixture.store.setAutoWorkflowEnabled(true)
        fixture.session.selectedWorkflow = AgentWorkflow.refactor.definition
        let manual = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertNil(manual)
        fixture.session.selectedWorkflow = nil
        for text in ["", "/compact"] {
            let ineligible = await fixture.viewModel.chooseAutoWorkflow(text: text, claim: fixture.claim, session: fixture.session)
            XCTAssertNil(ineligible)
        }
        fixture.session.providerSessionID = "restored-provider-conversation"
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        fixture.session.providerSessionID = nil
        fixture.session.hasLoadedPersistedState = false
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        fixture.session.hasLoadedPersistedState = true
        fixture.session.isMCPOriginated = true
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        fixture.session.isMCPOriginated = false
        fixture.session.parentSessionID = UUID()
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        let requests = await fixture.backend.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testSavedBindingAndUnknownProvenanceAreNotFreshEvenWithEmptyTranscript() async throws {
        let fixture = try await makeFixture()
        _ = fixture.viewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: fixture.session)
        fixture.session.hasLoadedPersistedState = true
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: fixture.session, text: Self.text))
        let untracked = AgentModeViewModel.TabSession(tabID: UUID())
        fixture.viewModel.test_installLiveSession(untracked)
        XCTAssertFalse(fixture.viewModel.autoWorkflowIsEligible(session: untracked, text: Self.text))
    }

    func testManualEditOrSettingChangeDuringJudgmentSupersedesAutomaticChoice() async throws {
        for edit in ["select", "select-clear", "disable", "service"] {
            let fixture = try await makeFixture(hold: true)
            let choosing = Task { await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session) }
            try await AsyncTestWait.waitUntil("workflow judgment started") { await fixture.backend.requestCount == 1 }
            if edit == "disable" {
                fixture.store.setAutoWorkflowEnabled(false)
            } else if edit == "service" {
                fixture.store.setModelRouterBackend(.jev)
            } else {
                fixture.viewModel.selectWorkflow(AgentWorkflow.refactor.definition)
                if edit == "select-clear" { fixture.viewModel.selectWorkflow(nil) }
            }
            await fixture.backend.release()
            let selection = await choosing.value
            XCTAssertNil(selection)
            XCTAssertEqual(fixture.session.selectedWorkflow?.builtInWorkflow, edit == "select" ? .refactor : nil)
        }
    }

    func testCatalogChangeInvalidatesSelectionAndLongTasksUseBoundedMaskedExcerpts() async throws {
        let fixture = try await makeFixture()
        let longText = String(repeating: "Review the parser in /Users/private/project for errors. ", count: 120)
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: longText, claim: fixture.claim, session: fixture.session)
        XCTAssertNotNil(selection)
        let requests = await fixture.backend.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertLessThan(request.textContext.count, 1500)
        XCTAssertFalse(request.textContext.contains("/Users/private"))
        fixture.viewModel.test_autoWorkflowCatalog = [AgentWorkflow.refactor.definition]
        XCTAssertNil(fixture.viewModel.effectiveWorkflow(session: fixture.session, autoWorkflow: selection))
    }

    func testRouterEnablementDoesNotCancelWorkflowConsumer() async throws {
        let fixture = try await makeFixture(hold: true)
        let choosing = Task { await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session) }
        try await AsyncTestWait.waitUntil("workflow judgment started") { await fixture.backend.requestCount == 1 }
        fixture.store.setModelRouterEnabled(true)
        await fixture.viewModel.modelRouterRuntime?.reconcileDemand()
        await fixture.backend.release()
        let selection = await choosing.value
        XCTAssertEqual(selection?.workflow.builtInWorkflow, .review)
    }

    func testPresentedCancellationRestoresDraftAndPreventsLateDispatch() async throws {
        let fixture = try await makeFixture(hold: true, presented: true)
        let choosing = Task { await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session) }
        try await AsyncTestWait.waitUntil("workflow judgment started") { await fixture.backend.requestCount == 1 }
        XCTAssertTrue(fixture.viewModel.ui.composer.pendingSubmissions[fixture.claim.attempt.id]?.isChoosingWorkflow == true)
        await fixture.viewModel.cancelPresentedComposerSubmission(id: fixture.claim.attempt.id)
        let selection = await choosing.value
        XCTAssertNil(selection)
        XCTAssertFalse(fixture.viewModel.composerSubmitRuntime.isCurrent(fixture.claim))
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), Self.text)
        XCTAssertTrue(fixture.session.items.isEmpty)
        await fixture.backend.release()
        XCTAssertTrue(fixture.viewModel.autoWorkflowJudgments.isEmpty)
    }

    func testUnsubmittedDraftReturnsWhenComposerCloses() async throws {
        let fixture = try await makeFixture(presented: true)
        fixture.viewModel.withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        XCTAssertTrue(fixture.claim.cancellation.isWithdrawn)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), Self.text)
    }

    func testLatePreparationRevalidationAndRejectedSendNeverInstallAutomaticPickerState() async throws {
        let fixture = try await makeFixture()
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        XCTAssertNotNil(selection)
        fixture.session.userWorkflowSelectionMutationGeneration &+= 1
        XCTAssertNil(fixture.viewModel.effectiveWorkflow(session: fixture.session, autoWorkflow: selection))
        let rejected = fixture.viewModel.submitUserTurn(text: "", tabID: fixture.session.tabID, autoWorkflow: selection)
        XCTAssertEqual(rejected, .blocked(message: ""))
        XCTAssertNil(fixture.session.selectedWorkflow)
    }

    func testEffectiveBuiltInWorkflowIsIncludedInAutoEffortJudgment() async throws {
        let fixture = try await makeFixture()
        fixture.store.setAutoEffortBackend(fixture.backend.id)
        fixture.store.setAutoEffortEnabled(true)
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        _ = await fixture.viewModel.submitUserTurnAfterAutoEffort(
            text: Self.text, claim: fixture.claim, session: fixture.session,
            destinationTabID: fixture.session.tabID, autoWorkflow: selection
        )
        let requests = await fixture.backend.requests
        let effort = try XCTUnwrap(requests.first { $0.consumerID == .autoEffort })
        XCTAssertTrue(effort.textContext.contains("BUILT_IN_WORKFLOW_CATEGORY:\nreview"))
        let custom = AgentWorkflowDefinition(customID: UUID(), displayName: "Private custom", template: "PRIVATE")
        XCTAssertFalse(AutoEffortModelPolicy.shouldJudgeWorkflow(custom))
    }

    func testWorkflowInvalidatedDuringEffortDropsStaleEffortSelection() async throws {
        let fixture = try await makeFixture(holdEffort: true)
        fixture.store.setAutoEffortBackend(fixture.backend.id)
        fixture.store.setAutoEffortEnabled(true)
        let selection = await fixture.viewModel.chooseAutoWorkflow(text: Self.text, claim: fixture.claim, session: fixture.session)
        let sending = Task {
            await fixture.viewModel.submitUserTurnAfterAutoEffort(
                text: Self.text, claim: fixture.claim, session: fixture.session,
                destinationTabID: fixture.session.tabID, autoWorkflow: selection
            )
        }
        try await AsyncTestWait.waitUntil("effort judgment started") { await fixture.backend.requestCount == 2 }
        fixture.store.setAutoWorkflowEnabled(false)
        await fixture.backend.release()
        let result = await sending.value
        XCTAssertEqual(result, .submitted)
        XCTAssertNil(fixture.session.items.first { $0.kind == .user }?.workflow)
        XCTAssertEqual(fixture.session.automationTurnAudit.last?.autoEffort.decision, .fallback)
        XCTAssertTrue(fixture.session.automationTurnAudit.last?.autoEffort.fallbackApplied == true)
    }

    private static let text = "Review the parser for correctness and edge cases"

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let store: GlobalSettingsStore
        let backend: WorkflowTestBackend
        let session: AgentModeViewModel.TabSession
        let claim: AgentModeViewModel.AgentComposerSubmitClaim
    }

    private func makeFixture(choice: WorkflowTestBackend.Choice = .review, hold: Bool = false, presented: Bool = false, holdEffort: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "AutoWorkflowSubmission.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        let backend = WorkflowTestBackend(choice: choice, hold: hold || holdEffort, heldConsumer: holdEffort ? .autoEffort : .autoWorkflow)
        store.setModelRouterBackend(backend.id)
        store.setModelRouterEnabled(false)
        store.setAutoWorkflowEnabled(true)
        let runtime = try AgentTaskRouterRuntime(registrations: [.init(service: backend)], demandSource: store)
        await runtime.reconcileDemand()
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Auto Workflow test must not launch Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") },
            testModelRouterSettingsStore: store
        )
        viewModel.modelRouterRuntime = runtime
        viewModel.test_autoWorkflowCatalog = [AgentWorkflow.review.definition, AgentWorkflow.refactor.definition]
        let workspace = WorkspaceModel(id: UUID(), dateModified: Date(), name: "Auto Workflow", repoPaths: [root.path], lastUsed: Date(), composeTabs: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5"
        session.selectedClaudeEffortRaw = "high"
        XCTAssertTrue(viewModel.autoWorkflowIsEligible(session: session, text: Self.text))
        viewModel.storeDraftText(for: tabID, Self.text)
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: Self.text)
        let result = presented ? viewModel.claimComposerSubmitForImmediatePresentation(attempt) : viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        guard case let .claimed(claim) = result else { throw NSError(domain: "AutoWorkflowTests", code: 1) }
        addTeardownBlock { @MainActor in
            await backend.release()
            viewModel.releaseComposerSubmitClaim(claim)
            await viewModel.test_retireAndCancelFixture()
            await runtime.teardown()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(viewModel: viewModel, store: store, backend: backend, session: session, claim: claim)
    }
}

private actor WorkflowTestBackend: DecisionService {
    enum Choice { case review, none, failure }
    nonisolated let id = DecisionServiceID(rawValue: "workflow-test")
    nonisolated let displayName = "Workflow Test"
    nonisolated let capabilities = AutoWorkflowPolicyTests.capabilities
    private let choice: Choice
    private var hold: Bool
    private let heldConsumer: DecisionConsumerID
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var requests: [FiniteChoiceDecisionRequest] = []
    var requestCount: Int {
        requests.count
    }

    init(choice: Choice, hold: Bool, heldConsumer: DecisionConsumerID) {
        self.choice = choice
        self.hold = hold
        self.heldConsumer = heldConsumer
    }

    func readinessSnapshot() -> DecisionReadiness {
        .ready(generation: 1, policyVersion: "test-v1")
    }

    func decide(_ request: FiniteChoiceDecisionRequest) async -> DecisionOutcome {
        requests.append(request)
        if hold, request.consumerID == heldConsumer { await withCheckedContinuation { gate = $0 } }
        if choice == .failure { return .failed(category: .transport, retryable: false, evidence: nil) }
        let key = request.consumerID == .autoWorkflow
            ? (choice == .none ? "workflow-none" : request.question.choices.first { $0.description.contains("Built-in category: review.") }?.opaqueKey)
            : request.question.choices.first?.opaqueKey
        return key.map { .selected(opaqueKey: $0, evidence: nil) } ?? .unavailable
    }

    func release() {
        hold = false
        gate?.resume()
        gate = nil
    }
}

/// Frozen current-main projection, retained only as the equivalence oracle for this refactor.
@MainActor
private extension AgentModeViewModel {
    func referenceCurrentComposerProps(tabID explicitTabID: UUID? = nil) -> AgentComposerProps {
        let tabID = explicitTabID ?? currentTabID
        let session = tabID.flatMap { sessions[$0] }
        let isMCPControlled = isMCPControlled(tabID: tabID)
        let isCodexRunActive: Bool = {
            guard selectedAgent == .codexExec, let tabID else { return false }
            return isTabRunning(tabID)
        }()
        let cancelTarget = composerRunCancelTarget(tabID: tabID)
        let submitTarget = makeComposerSubmitTarget(tabID: tabID, session: session)
        let acpControls = acpModelParameterControls(session: session)
        // Cursor's catalog can refresh while a run is active. Metadata disappearing must
        // not unlock a model/configuration already captured by that run.
        let acpRunLocksModelControls = session?.runState.isActive == true
            && (selectedAgent == .cursor || !acpControls.isEmpty)
        let routerControlsFreshTask = session.map(isGlobalModelRouterControllingFreshTask) ?? false
        let selectedRouterServiceID = routerControlsFreshTask
            ? modelRouterSettingsStore.modelRouterConfiguration().selectedBackendID : nil
        let automaticRouterServiceName = selectedRouterServiceID.flatMap { modelRouterRuntime?.serviceDisplayNamesByID[$0] }
        let autoEffortConfiguration = modelRouterSettingsStore.autoEffortConfiguration()
        let autoEffortServiceName = autoEffortConfiguration.enabled
            ? autoEffortConfiguration.selectedBackendID.flatMap { modelRouterRuntime?.serviceDisplayNamesByID[$0] } ?? "Unavailable service"
            : nil
        return AgentComposerProps(
            computerUse: computerUseComposerProps(session: session),
            imageAttachmentNotice: imageAttachmentNotice,
            submitDisabledReason: composerSubmitDisabledReason(tabID: tabID, session: session),
            currentTabID: tabID,
            submitTarget: submitTarget,
            attachments: AgentAttachmentStripSnapshot(
                scopeTabID: tabID,
                attachments: pendingFileAttachments,
                taggedFileAttachments: pendingTaggedFileAttachments
            ),
            runState: runState,
            cancelTarget: cancelTarget,
            backgroundCancelTarget: composerOracleBackgroundCancelTarget(tabID: tabID),
            isAgentBusy: isAgentBusy,
            isWaitingForInstruction: isWaitingForInstruction,
            canUseLinkedAgentSession: hasLinkedAgentSession(for: tabID),
            isCurrentTabMCPControlled: isMCPControlled,
            areModelControlsDisabled: isMCPControlled || acpRunLocksModelControls || routerControlsFreshTask,
            providerControls: activeProviderControlsBinding,
            isCodexRunActive: isCodexRunActive,
            hasAvailableAgentProviders: hasAvailableAgentProviders,
            canSendWithCurrentProvider: canSendWithCurrentProvider,
            isRoutingFreshTask: tabID.map { freshTaskRoutingByTabID[$0] != nil } ?? false,
            isGlobalModelRouterControllingFreshTask: routerControlsFreshTask,
            automaticRouterServiceName: automaticRouterServiceName,
            autoEffortServiceName: autoEffortServiceName,
            unavailableSelectedAgentMessage: unavailableSelectedAgentMessage,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            selectedModelDisplayName: selectedModelDisplayName,
            selectedReasoningEffortRaw: selectedReasoningEffortRaw,
            selectedReasoningEffortDisplayName: selectedReasoningEffortDisplayName,
            acpModelParameterControls: acpControls,
            availableAgents: availableAgents,
            isProviderPickerLockedForCurrentTab: isProviderPickerLocked(tabID: tabID),
            lockedAgentSelectionMessage: lockedAgentSelectionMessage(tabID: tabID),
            autoEditEnabled: autoEditEnabled,
            stagedSlashCommand: stagedSlashCommandProps(tabID: tabID),
            draftRestorationEvent: draftRestorationEvent.map(AgentDraftRestorationProps.init),
            fileTagLookupContextIdentity: agentWorkspaceLookupContextIdentity(tabID: tabID, session: session)
        )
    }
}

@MainActor
final class AgentComposerProjectionEquivalenceTests: XCTestCase {
    func testCurrentWorkspaceProjectionMatchesFrozenMainAcrossProviderRunAndAutomationMatrix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CC-equivalence-\(UUID().uuidString)"))
        let settings = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Projection must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "projection only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        vm.modelRouterSettingsStore = settings
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let freshID = UUID()
        vm.test_setCurrentTabIDOverride(freshID)
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let tabID = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = vm.session(for: tabID)
        defer { session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        }
        for agent in [AgentProviderKind.claudeCode, .codexExec, .cursor] {
            for state in [AgentSessionRunState.idle, .running, .waitingForUser] {
                for managed in [false, true] {
                    session.selectedAgent = agent
                    session.selectedModelRaw = AgentModelCatalog.defaultModelRaw(for: agent)
                    session.runState = state
                    session.isMCPOriginated = managed
                    session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/explicit.txt"), title: "explicit.txt", fileName: "explicit.txt")]
                    vm.updateBindingsFromSession(session)
                    settings.setAutoEffortEnabled(managed, commit: false)
                    settings.setModelRouterEnabled(managed, commit: false)
                    XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps(), "\(agent) / \(state) / managed \(managed)")
                    XCTAssertEqual(vm.makeStatusPillsSnapshot(), vm.referenceCurrentStatusSnapshot(), "Status \(agent) / \(state) / managed \(managed)")
                }
            }
        }
    }

    func testExplicitEditorSubjectAndCanonicalRestorationDoNotFollowForegroundTab() {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Editor must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "editor only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = vm.session(for: foregroundID), target = vm.session(for: targetID)
        defer { for session in [foreground, target] {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        } }
        let subject = AgentComposerSubject.tab(targetID)
        XCTAssertTrue(subject.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(subject.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(AgentComposerSubject.currentTab.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertTrue(AgentComposerSubject.currentTab.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        let actions = AgentComposerActions.make(vm: vm, subject: subject, composerUI: AgentComposerUIStore(), windowID: 0)
        vm.storeDraftText(for: foregroundID, "foreground untouched")
        actions.storeDraft(targetID, "newer typing", 0)
        vm.restoreComposerDraft(tabID: targetID, text: "rejected message\nnewer typing", message: "attachment refused", strategy: .replaceAlways)
        vm.reportImageAttachmentBlocked(.agentBusy, tabID: targetID)
        let props = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertEqual(props.imageAttachmentNotice?.tabID, targetID)
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).imageAttachmentNotice)
        XCTAssertEqual(props.draftRestorationEvent?.tabID, targetID)
        XCTAssertEqual(props.draftRestorationEvent?.text, "rejected message\nnewer typing")
        XCTAssertEqual(vm.draftRuntime.text(for: foregroundID), "foreground untouched")
        XCTAssertEqual(vm.currentTabID, foregroundID)
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).draftRestorationEvent)
        actions.storeDraft(targetID, "rejected message\nnewer typing\nmore typing", 0)
        vm.restoreComposerDraft(tabID: foregroundID, text: "foreground rejection", message: "other tab", strategy: .replaceAlways)
        let coalesced = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertNil(coalesced.draftRestorationEvent, "Another tab may supersede the window-global signal")
        XCTAssertEqual(coalesced.draftText, "rejected message\nnewer typing\nmore typing", "Exact editor must still observe all canonical restoration and newer text")
    }

    func testFreshComposerDefaultsReadSavedPreferenceRatherThanHistoricalTab() throws {
        let name = "CC-fresh-defaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AgentProviderKind.cursor.rawValue, forKey: "agentMode.lastUsedAgent")
        defaults.set([AgentProviderKind.cursor.rawValue: AgentModel.cursorAuto.rawValue], forKey: "agentMode.lastUsedModelsByAgent")
        let fresh = AgentModeViewModel.freshComposerSelection(defaults: defaults)
        XCTAssertEqual(fresh.agent, .cursor)
        XCTAssertEqual(fresh.modelRaw, AgentModel.cursorAuto.rawValue)
    }

    func testExplicitSlashSuggestionsUseSubjectProviderWithoutActivatingIt() async {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Suggestions must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "suggestions only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = vm.session(for: foregroundID), target = vm.session(for: targetID)
        defer { for session in [foreground, target] {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        } }
        foreground.selectedAgent = .claudeCode
        target.selectedAgent = .codexExec
        target.codexConversationID = "fixture-thread"
        let expected = vm.codexCoordinator.nativeSlashCommandSuggestions(for: target, query: "compact", limit: 1)
        let actual = await vm.slashSkillSuggestions(for: "compact", tabID: targetID)
        XCTAssertFalse(expected.isEmpty)
        for suggestion in expected {
            XCTAssertTrue(actual.contains { $0.relativePath == suggestion.relativePath })
        }
        XCTAssertEqual(vm.currentTabID, foregroundID)
        let before = Set(vm.sessions.keys)
        let missing = await vm.slashSkillSuggestions(for: "", tabID: UUID())
        XCTAssertTrue(missing.isEmpty)
        XCTAssertEqual(Set(vm.sessions.keys), before)
    }

    func testUnhostedDraftUsesSameProjectionWithLiveLocalOptionsAndNoSubmitTarget() {
        let draft = AgentComposerDraftState(text: "message", agent: .codexExec, model: AgentModelCatalog.defaultModelRaw(for: .codexExec), effort: "low")
        let props = AgentComposerProjection.props(vm: nil, subject: .draft(draft.id), draft: draft)
        XCTAssertEqual(props.currentTabID, draft.id)
        XCTAssertEqual(props.draftText, "message")
        XCTAssertEqual(props.selectedModelRaw, draft.model)
        XCTAssertEqual(props.selectedReasoningEffortRaw, "low")
        XCTAssertNil(props.submitTarget, "Typing must never allocate a session/writer")
        XCTAssertNil(props.submitDisabledReason)
        XCTAssertFalse(props.areModelControlsDisabled)
        XCTAssertNotNil(props.providerControls)
        XCTAssertFalse(props.availableAgents.isEmpty)
        XCTAssertEqual(props.autoEditEnabled, draft.autoEdit)
    }

    func testWorkspaceActivationAdoptingAndRefusedGateSubmitTargetWithoutThrowawaySessions() async {
        struct StubPreparationFailure: Error {}

        let freshTab = ComposeTabState(id: UUID(), name: "Fresh")
        let workspace = WorkspaceModel(
            id: UUID(),
            dateModified: Date(),
            name: "Activation Composer Gate Fixture",
            repoPaths: [],
            lastUsed: Date(),
            composeTabs: [freshTab],
            activeComposeTabID: freshTab.id
        )
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Composer gate test must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "composer gate test") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        vm.test_setCurrentTabIDOverride(freshTab.id)

        let enteredPreparation = expectation(description: "entered canonicalWorkspaceHostPreparation")
        var releasePreparation: CheckedContinuation<Void, Never>?
        vm.canonicalWorkspaceHostPreparation = { _, _, _ in
            await withCheckedContinuation { continuation in
                releasePreparation = continuation
                enteredPreparation.fulfill()
            }
            throw StubPreparationFailure()
        }
        defer { releasePreparation?.resume() }

        let owner = vm.test_receiveWorkspaceSwitchNotification(workspace)
        let adoptionTask = Task { @MainActor in
            await vm.test_handleWorkspaceSwitch(workspace, owner: owner)
        }
        await fulfillment(of: [enteredPreparation], timeout: 2)

        // 1. Transient adopting: nil submitTarget, zero throwaway session churn, loading reason.
        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.refusedWorkspaceActivationOwner)
        XCTAssertNil(vm.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))
        XCTAssertTrue(vm.sessions.isEmpty)
        XCTAssertNil(vm.ui.composer.props.submitTarget)
        XCTAssertEqual(vm.ui.composer.props.submitDisabledReason, "Wait for this workspace to finish loading.")

        let adoptingPropsFirst = vm.makeComposerProps(tabID: freshTab.id)
        let adoptingPropsSecond = vm.makeComposerProps(tabID: freshTab.id)
        XCTAssertEqual(
            adoptingPropsFirst,
            adoptingPropsSecond,
            "Repeated composer syncs during adoption must not churn throwaway session identities"
        )
        XCTAssertNil(adoptingPropsFirst.submitTarget)
        XCTAssertEqual(adoptingPropsFirst.submitDisabledReason, "Wait for this workspace to finish loading.")

        // Command Center unbound drafts borrowing this VM as a catalog donor must not inherit its adoption gate.
        let donorDraft = AgentComposerDraftState(text: "draft")
        XCTAssertNil(
            AgentComposerProjection.props(vm: vm, subject: .draft(donorDraft.id), draft: donorDraft).submitDisabledReason
        )

        // 2. Refused activation (#1866): nil submitTarget, distinct failure reason published to UI store.
        releasePreparation?.resume()
        releasePreparation = nil
        await adoptionTask.value

        XCTAssertEqual(vm.refusedWorkspaceActivationOwner, owner)
        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))
        XCTAssertTrue(vm.sessions.isEmpty)

        let refusedPropsFirst = vm.makeComposerProps(tabID: freshTab.id)
        let refusedPropsSecond = vm.makeComposerProps(tabID: freshTab.id)
        XCTAssertEqual(refusedPropsFirst, refusedPropsSecond)
        XCTAssertNil(refusedPropsFirst.submitTarget)
        XCTAssertEqual(
            refusedPropsFirst.submitDisabledReason,
            AgentModeViewModel.workspaceActivationFailureMessage
        )
        XCTAssertEqual(
            vm.ui.composer.props.submitDisabledReason,
            AgentModeViewModel.workspaceActivationFailureMessage
        )
        XCTAssertNotEqual(refusedPropsFirst.submitDisabledReason, adoptingPropsFirst.submitDisabledReason)

        // 3. Retry re-entering preparation immediately replaces the stale refusal reason with loading state.
        let retryEnteredPreparation = expectation(description: "re-entered canonicalWorkspaceHostPreparation on Retry")
        var releaseRetryPreparation: CheckedContinuation<Void, Never>?
        vm.canonicalWorkspaceHostPreparation = { _, _, _ in
            await withCheckedContinuation { continuation in
                releaseRetryPreparation = continuation
                retryEnteredPreparation.fulfill()
            }
            throw StubPreparationFailure()
        }
        defer { releaseRetryPreparation?.resume() }

        let retryOwner = vm.test_receiveWorkspaceSwitchNotification(workspace)
        let retryTask = Task { @MainActor in
            await vm.test_handleWorkspaceSwitch(workspace, owner: retryOwner)
        }
        await fulfillment(of: [retryEnteredPreparation], timeout: 2)

        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.refusedWorkspaceActivationOwner)
        XCTAssertTrue(vm.sessions.isEmpty)
        XCTAssertNil(vm.ui.composer.props.submitTarget)
        XCTAssertEqual(vm.ui.composer.props.submitDisabledReason, "Wait for this workspace to finish loading.")

        releaseRetryPreparation?.resume()
        releaseRetryPreparation = nil
        await retryTask.value

        await vm.test_retireAndCancelFixture()
    }
}

@MainActor
private extension AgentModeViewModel {
    func referenceCurrentStatusSnapshot() -> AgentStatusPillsSnapshot {
        #if DEBUG
            test_statusPillsSnapshotBuildCount += 1
        #endif
        return AgentStatusPillsSnapshot(
            currentTabID: currentTabID,
            selectedWorkflow: selectedWorkflow,
            stagedSlashCommand: stagedSlashCommandProps(tabID: currentTabID),
            selectedAgent: selectedAgent,
            autoEditPermissionGuidance: autoEditPermissionGuidance,
            runState: runState,
            autoEditEnabled: autoEditEnabled,
            interviewFirst: interviewFirst,
            modelRouter: modelRouterPillProps(),
            autoEffort: autoEffortPillProps(),
            executionLocation: executionLocationProps(tabID: currentTabID),
            activeAgentSessionID: activeSession?.activeAgentSessionID,
            activeRunID: activeSession?.runID,
            monitor: currentMonitorPillProps(),
            reprompt: repromptPillProps()
        )
    }
}
