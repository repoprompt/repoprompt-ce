import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentSessionComposerSubmitRuntimeTests: XCTestCase {
    private func boundFixture() -> (AgentSessionRuntimeStore.Scope, AgentTabSession, AgentSessionRuntimeStore.Command) {
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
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
                XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkDeliveryReadiness.snapshot(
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
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkDeliveryReadiness.snapshot(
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
        let original = AgentFileAttachment(source: .url("https://example.invalid/original.png"))
        let newer = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        let tagged = AgentTaggedFileAttachment(relativePath: "Note.swift", displayName: "Note.swift")
        let row = AgentChatItem.user("original", attachments: [original], taggedFileAttachments: [tagged], sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        claim.cancellation.recordOptimisticInput(row.id, on: session)
        session.pendingFileAttachments = [newer]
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
        XCTAssertEqual(session.pendingFileAttachments, [original, newer])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tagged])
        XCTAssertFalse(session.items.contains { $0.id == row.id })
        session.pendingFileAttachments = [newer]
        session.draftText += " after Stop"
        XCTAssertNil(session.activeComposerSubmitAttempt)
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertTrue(session.isComposerSubmissionInFlight, "Hiding a claim is not a producer-drain receipt")
        XCTAssertTrue(scope.settlement(for: session).blockers.contains(.pendingStart))
        gate.finish(())
        await producer.value
        await claim.cancellation.finalized.value()
        XCTAssertFalse(reachedPrologue)
        XCTAssertEqual(session.draftText, "original\nnewer typing after Stop")
        XCTAssertEqual(session.pendingFileAttachments, [newer])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tagged])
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
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkDeliveryReadiness.snapshot(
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
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkDeliveryReadiness.snapshot(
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
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(AgentSessionLinkDeliveryReadiness.snapshot(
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
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let source = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let destination = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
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
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/source.png"))
        let row = AgentChatItem.user("source draft", attachments: [attachment], sequenceIndex: destination.nextSequenceIndex)
        destination.appendItem(row)
        claim.cancellation.recordOptimisticInput(row.id, on: destination)
        let fence = try XCTUnwrap(claim.cancellation.pendingStartFence(for: destination))
        XCTAssertTrue(claim.cancellation.withdraw(on: destination))
        XCTAssertFalse(fence.permitsStart(of: destination))
        XCTAssertEqual(source.draftText, "source draft")
        XCTAssertEqual(destination.draftText, "destination draft")
        XCTAssertEqual(source.pendingFileAttachments, [attachment])
        XCTAssertTrue(destination.pendingFileAttachments.isEmpty)
        XCTAssertFalse(destination.items.contains { $0.id == row.id })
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
            let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
            let source = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
            let destination = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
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
        let replacement = AgentTabSession(tabID: session.tabID, reconcileContextWindow: { _ in })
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
        let scope = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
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
