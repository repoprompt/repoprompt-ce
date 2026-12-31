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

    func testExplicitSteerRequiresTheSameAttemptAndLiveProviderRoute() throws {
        let (scope, session, command) = boundFixture()
        let runID = UUID()
        session.installRunID(runID)
        session.beginRunAttempt(source: "composer-steer")
        session.runState = .running
        let attemptID = try XCTUnwrap(session.activeRunAttemptID)
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        let steer = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "steer", requiresActiveSteering: true
        )
        func route(approval: Bool = false, images: Bool = false) -> AgentSessionInputRouting {
            .init(
                provider: .cursor, state: .running, hasContinuation: false, hasImages: images,
                hasApproval: approval, acpPromptAvailable: true
            )
        }
        XCTAssertTrue(steer.permitsDelivery(runID: runID, runAttemptID: attemptID, routing: route()))
        XCTAssertFalse(steer.permitsDelivery(runID: UUID(), runAttemptID: attemptID, routing: route()))
        XCTAssertFalse(steer.permitsDelivery(runID: runID, runAttemptID: UUID(), routing: route()))
        XCTAssertFalse(steer.permitsDelivery(runID: runID, runAttemptID: attemptID, routing: route(approval: true)))
        XCTAssertFalse(steer.permitsDelivery(runID: runID, runAttemptID: attemptID, routing: route(images: true)))
        XCTAssertTrue(attempt(target).permitsDelivery(runID: UUID(), runAttemptID: UUID(), routing: route(approval: true)))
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
        let attachment = scope.presentation.attach(session, presenter: TestAgentSessionPresenter(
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

    func testClaimPopulatesImmutableValueReceipt() throws {
        let (scope, session, command) = boundFixture()
        session.draftText = "queued message"
        let generation = session.draftMutationGeneration
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        let submission = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 2, noticeRevision: 1,
            rawDraftSnapshot: "queued message", draftOrigin: .session
        )
        guard case let .claimed(claim) = scope.submissions.claim(submission, command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }
        session.draftText = "Newer draft"
        let cleanup = try XCTUnwrap(scope.submissions.cleanupClaim(attempt: submission, session: session))
        XCTAssertNotEqual(session.draftMutationGeneration, generation)
        XCTAssertEqual(cleanup.receipt, claim.receipt)
        XCTAssertEqual(claim.receipt.attemptID, submission.id)
        XCTAssertEqual(claim.receipt.sourceTabID, session.tabID)
        XCTAssertEqual(claim.receipt.sourceTabSessionIdentity, ObjectIdentifier(session))
        XCTAssertEqual(claim.receipt.draftMutationGeneration, generation)
        XCTAssertEqual(claim.receipt.route, .existingAgentSession)
        XCTAssertEqual(claim.receipt.draftOrigin, .session)
        XCTAssertEqual(claim.receipt.expectedWriterIdentity, command.identity)
    }

    func testPublicationRejectsAnotherCurrentWriterInTheSameScope() throws {
        let (scope, session, command) = boundFixture()
        let other = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        scope.installSession(other)
        other.installPersistentSessionBinding(.init(tabID: other.tabID, sessionID: UUID(), workspaceID: UUID()))
        other.hasLoadedPersistedState = true
        other.recordRestorationAuthoritative(.persistedPayloadApplied)
        let otherCommand = try scope.admit(session: other)
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected original claim")
        }
        defer { scope.submissions.release(claim) }
        XCTAssertTrue(claim.ownsInput(to: session))
        XCTAssertTrue(otherCommand.isCurrent)
        let published = scope.submissions.publishCanonicalInput(
            .user("Wrong writer"), claim: claim, hostIsCurrent: { true }, command: otherCommand,
            registersLocalComposerOrigin: true
        )
        XCTAssertNil(published)
        XCTAssertNil(claim.cancellation.optimisticUserItemID)
        for writer in [session, other] {
            XCTAssertTrue(writer.items.isEmpty)
            XCTAssertTrue(writer.pendingTurnRuntimeAnchors.isEmpty)
        }
    }

    private final class PeerInput: AgentPeerComposerInput {
        var current = true

        func isCurrent(for _: AgentTabSession) -> Bool {
            current
        }

        func accepted() {
            XCTFail("A stale peer must not be consumed")
        }

        func restore() {}
    }

    func testPeerLosingOwnershipBeforePublicationLeavesNoRow() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        let submission = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0,
            rawDraftSnapshot: "Peer text", draftOrigin: .peerWindow
        )
        guard case let .claimed(claim) = scope.submissions.claim(submission, command: command) else {
            return XCTFail("Expected peer claim")
        }
        defer { scope.submissions.release(claim) }
        let peer = PeerInput()
        claim.cancellation.peerInput = peer
        let admission = scope.submissions.acceptCanonicalInputCore(
            row: .user("Peer text"), claim: claim, stopFence: nil, registersLocalComposerOrigin: false,
            consumesPreparedAttachments: false, restorationDraftText: "Peer text", workflowMutationGeneration: nil,
            hostIsCurrent: { true },
            beforePublish: { _ in peer.current = false },
            makePayload: { published, _ in published.publication.item.id },
            enqueue: { _, _, _, _, _ in
                XCTFail("Stale peer enqueued")
                return nil
            }
        )
        XCTAssertFalse(peer.current)
        XCTAssertEqual(admission, .refused(AgentSessionComposerSubmitRuntime.staleTargetMessage))
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertNil(claim.cancellation.optimisticUserItemID)
    }

    func testStopFromSynchronousPublicationWithdrawsRowAndAnchorBeforeEnqueue() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        let text = "Cancel during publication"
        session.draftText = text
        let submission = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: text
        )
        guard case let .claimed(claim) = scope.submissions.claim(submission, command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }
        scope.submissions.captureSubmittedDraft(claim)
        XCTAssertTrue(session.draftText.isEmpty)
        let prior = session.onSourceItemsChanged
        defer { session.onSourceItemsChanged = prior }
        session.onSourceItemsChanged = { writer, mutation in
            writer.onSourceItemsChanged = prior
            prior?(writer, mutation)
            XCTAssertTrue(claim.cancellation.withdraw(on: writer))
        }
        let admission = scope.submissions.acceptCanonicalInputCore(
            row: .user(text), claim: claim, stopFence: nil, registersLocalComposerOrigin: true,
            consumesPreparedAttachments: true, restorationDraftText: text, workflowMutationGeneration: nil,
            hostIsCurrent: { true },
            makePayload: { published, _ in published.publication.item.id },
            enqueue: { _, _, _, _, _ in
                XCTFail("Withdrawn input reached the provider")
                return nil
            }
        )
        XCTAssertEqual(admission, .refused(AgentSessionComposerSubmitRuntime.staleTargetMessage))
        XCTAssertTrue(claim.cancellation.isWithdrawn)
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertFalse(session.hasSentFirstMessage)
        XCTAssertNil(session.lastUserMessageAt)
        XCTAssertEqual(session.draftText, text)
        claim.cancellation.restoreOwedDraftIfNeeded()
        XCTAssertEqual(session.draftText, text)
    }

    func testTextOnlyStopRestoresConsumedWorkflowUnlessTheUserChangedIt() throws {
        let review = AgentWorkflowDefinition(builtIn: .review)
        let replacement = AgentWorkflowDefinition(builtIn: .build)
        let cases: [(changed: Bool, selection: AgentWorkflowDefinition?)] = [(false, nil), (true, replacement), (true, nil)]
        for (changed, selection) in cases {
            let (scope, session, command) = boundFixture()
            let prior = AgentChatItem.user("Previous turn")
            if changed { session.appendItem(prior) }
            session.selectedWorkflow = review
            session.draftText = "Original"
            let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
            let submission = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "Original"
            )
            guard case let .claimed(claim) = scope.submissions.claim(submission, command: command) else {
                return XCTFail("Expected claim")
            }
            defer { scope.submissions.release(claim) }
            scope.submissions.captureSubmittedDraft(claim)
            var receipt: AgentSessionMessageDelivery.Receipt?
            let admission = scope.submissions.acceptCanonicalInputCore(
                row: .user("Original", workflow: review), claim: claim, stopFence: nil,
                registersLocalComposerOrigin: true, consumesPreparedAttachments: true,
                restorationDraftText: "Original", workflow: review,
                workflowMutationGeneration: session.userWorkflowSelectionMutationGeneration,
                hostIsCurrent: { true },
                makePayload: { published, _ in published.publication.item.id },
                enqueue: { _, _, _, _, delivery in
                    receipt = delivery
                    return nil
                }
            )
            XCTAssertEqual(admission, .queued)
            XCTAssertNil(session.selectedWorkflow)
            session.draftText = "Next"
            if changed {
                session.selectedWorkflow = selection
                session.userWorkflowSelectionMutationGeneration &+= 1
            }
            XCTAssertTrue(claim.cancellation.withdraw(on: session))
            XCTAssertEqual(session.items.map(\.id), changed ? [prior.id] : [])
            XCTAssertEqual(session.hasSentFirstMessage, changed)
            XCTAssertEqual(session.lastUserMessageAt, changed ? prior.timestamp : nil)
            let expected = changed ? selection : review
            XCTAssertEqual(session.selectedWorkflow, expected)
            XCTAssertTrue(try XCTUnwrap(receipt).settle(.notDispatched("Late refusal")))
            XCTAssertEqual(session.draftText, "Original\nNext")
            XCTAssertEqual(session.selectedWorkflow, expected)
            XCTAssertEqual(session.items.map(\.id), changed ? [prior.id] : [])
        }
    }

    private final class BindingProbe: AgentSessionPresenter {
        var sessions: [ObjectIdentifier] = []

        func binding(_ session: AgentTabSession) {
            sessions.append(ObjectIdentifier(session))
        }
    }

    func testAcceptCanonicalInputCorePublishesConsumesAttachmentsAndAccepts() throws {
        let (scope, session, command) = boundFixture()
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/shot.png"))
        let taggedFile = AgentTaggedFileAttachment(relativePath: "file.swift", displayName: "file.swift")
        let workflow = AgentWorkflowDefinition(builtIn: .review)
        session.pendingFileAttachments = [attachment]
        session.pendingTaggedFileAttachments = [taggedFile]
        session.selectedWorkflow = workflow
        let workflowGeneration = session.userWorkflowSelectionMutationGeneration

        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }

        let probe = BindingProbe()
        let presenter = scope.presentation.attach(session, presenter: probe)
        defer { scope.presentation.detach(presenter) }

        let row = AgentChatItem.user(
            "Ship stage 3B",
            attachments: [attachment],
            taggedFileAttachments: [taggedFile],
            sequenceIndex: 0
        )
        var acceptedRowID: UUID?
        let admission = scope.submissions.acceptCanonicalInputCore(
            row: row,
            claim: claim,
            stopFence: nil,
            registersLocalComposerOrigin: true,
            consumesPreparedAttachments: true,
            restorationDraftText: "Ship stage 3B",
            workflow: workflow,
            workflowMutationGeneration: workflowGeneration,
            hostIsCurrent: { true },
            makePayload: { published, _ in published.publication.item.id },
            enqueue: { _, _, _, _, receipt in
                receipt.settle(.accepted)
                return nil
            },
            didAccept: { payloadID, _ in
                acceptedRowID = payloadID
            }
        )

        XCTAssertEqual(admission, .queued)
        XCTAssertEqual(acceptedRowID, row.id)
        XCTAssertEqual(session.items.map(\.id), [row.id])
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertNil(session.selectedWorkflow)
        XCTAssertEqual(probe.sessions, [ObjectIdentifier(session)])
    }

    func testAcceptCanonicalInputCoreRefusesStaleHostAndPrePublishFailureWithoutMutatingSession() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }

        let row = AgentChatItem.user("Blocked", sequenceIndex: 0)
        let staleAdmission = scope.submissions.acceptCanonicalInputCore(
            row: row,
            claim: claim,
            stopFence: nil,
            registersLocalComposerOrigin: false,
            consumesPreparedAttachments: false,
            restorationDraftText: "Blocked",
            workflowMutationGeneration: nil,
            hostIsCurrent: { false },
            makePayload: { published, _ in published.publication.item.id },
            enqueue: { _, _, _, _, _ in nil }
        )
        XCTAssertEqual(staleAdmission, .refused(AgentSessionComposerSubmitRuntime.staleTargetMessage))
        XCTAssertTrue(session.items.isEmpty)

        let prePublishAdmission = scope.submissions.acceptCanonicalInputCore(
            row: row,
            claim: claim,
            stopFence: nil,
            registersLocalComposerOrigin: false,
            consumesPreparedAttachments: false,
            restorationDraftText: "Blocked",
            workflowMutationGeneration: nil,
            hostIsCurrent: { true },
            validatePrePublish: { _ in "Handover requires review." },
            makePayload: { published, _ in published.publication.item.id },
            enqueue: { _, _, _, _, _ in nil }
        )
        XCTAssertEqual(prePublishAdmission, .refused("Handover requires review."))
        XCTAssertTrue(session.items.isEmpty)
    }

    func testAcceptCanonicalInputCoreRollsBackImmediatelyAndPreservesNewerTypingOnDelayedRefusal() throws {
        // Case 1: Immediate enqueue refusal rolls back row and restores draft.
        do {
            let (scope, session, command) = boundFixture()
            let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
            guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
                return XCTFail("Expected claim")
            }
            defer { scope.submissions.release(claim) }

            var rejectedMessage: String?
            let row = AgentChatItem.user("Immediate refusal", sequenceIndex: 0)
            let admission = scope.submissions.acceptCanonicalInputCore(
                row: row,
                claim: claim,
                stopFence: nil,
                registersLocalComposerOrigin: true,
                consumesPreparedAttachments: false,
                restorationDraftText: "Immediate refusal",
                workflowMutationGeneration: nil,
                hostIsCurrent: { true },
                makePayload: { published, _ in published.publication.item.id },
                rejectedPresentation: { rejectedMessage = $0 },
                enqueue: { _, _, _, _, _ in "Active send refused." }
            )

            XCTAssertEqual(admission, .refused("Active send refused."))
            XCTAssertTrue(session.items.isEmpty)
            XCTAssertFalse(session.hasSentFirstMessage)
            XCTAssertNil(session.lastUserMessageAt)
            XCTAssertEqual(session.draftText, "Immediate refusal")
            XCTAssertEqual(rejectedMessage, "Active send refused.")
        }

        // Case 2: Delayed refusal after files were released and newer typing/items arrived
        // retains the row, restores released attachments above newer typing, and appends a diagnostic.
        do {
            let (scope, session, command) = boundFixture()
            let attachment = AgentFileAttachment(source: .url("https://example.invalid/diagram.png"))
            session.pendingFileAttachments = [attachment]
            let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
            guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
                return XCTFail("Expected claim")
            }
            defer { scope.submissions.release(claim) }

            var capturedReceipt: AgentSessionMessageDelivery.Receipt?
            var rejectedMessage: String?
            let row = AgentChatItem.user("Queued with image", attachments: [attachment], sequenceIndex: 0)
            let admission = scope.submissions.acceptCanonicalInputCore(
                row: row,
                claim: claim,
                stopFence: nil,
                registersLocalComposerOrigin: true,
                consumesPreparedAttachments: true,
                restorationDraftText: "Queued with image",
                workflowMutationGeneration: nil,
                hostIsCurrent: { true },
                makePayload: { published, _ in published.publication.item.id },
                rejectedPresentation: { rejectedMessage = $0 },
                enqueue: { _, _, _, _, receipt in
                    capturedReceipt = receipt
                    return nil
                }
            )

            XCTAssertEqual(admission, .queued)
            XCTAssertTrue(session.pendingFileAttachments.isEmpty)

            // User starts typing a new message and a streaming row lands before delayed refusal.
            session.draftText = "Next thought"
            session.appendItem(.assistant("Streaming delta", sequenceIndex: session.nextSequenceIndex))

            let rolledBackRow = try XCTUnwrap(capturedReceipt).settle(.notDispatched("Provider rejected start."))
            XCTAssertFalse(rolledBackRow)
            XCTAssertNil(rejectedMessage)
            XCTAssertTrue(session.items.contains { $0.id == row.id })
            XCTAssertEqual(session.pendingFileAttachments.map(\.id), [attachment.id])
            XCTAssertEqual(session.draftText, "Queued with image\nNext thought")
            XCTAssertEqual(session.items.last?.recoveryDiagnostic?.outcome, AgentSessionMessageDelivery.DiagnosticKind.notDispatched.rawValue)
        }
    }

    func testRestoreUnsentInputShortCircuitsAfterPendingStartWithdrawal() throws {
        let (scope, session, command) = boundFixture()
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/note.png"))
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }

        let row = AgentChatItem.user("Withdraw me", attachments: [attachment], sequenceIndex: session.nextSequenceIndex)
        let published = try XCTUnwrap(scope.submissions.publishCanonicalInput(
            row, claim: claim, hostIsCurrent: { true }, command: command, registersLocalComposerOrigin: true
        ))
        XCTAssertTrue(claim.cancellation.withdraw(on: session))
        XCTAssertEqual(session.pendingFileAttachments, [attachment])
        XCTAssertTrue(session.items.isEmpty)
        // User removes restored attachment after Stop.
        session.pendingFileAttachments.removeAll()

        var presentedRejection = false
        let payload = AgentSessionComposerSubmitRuntime.CanonicalRollbackPayload(
            publication: published.publication,
            draftText: "Withdraw me",
            workflow: nil,
            workflowMutationGeneration: nil,
            anchorRollback: published.anchorRollback,
            localComposerCandidate: published.localComposerCandidate,
            isCodexProviderSwitchHandover: false
        )
        XCTAssertTrue(scope.submissions.restoreUnsentInput(
            payload, claim: claim, message: "Late refusal",
            rejectedPresentation: { _ in presentedRejection = true }, releasedFiles: true
        ))
        XCTAssertFalse(presentedRejection)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
    }

    func testRecordInputDiagnosticAppendsOnceForLiveWriterAndIgnoresStaleMembership() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }

        let row = AgentChatItem.user("Hello", sequenceIndex: 0)
        let published = try XCTUnwrap(scope.submissions.publishCanonicalInput(
            row, claim: claim, hostIsCurrent: { true }, command: command, registersLocalComposerOrigin: false
        ))
        scope.submissions.recordInputDiagnostic(published.publication, outcome: .deliveryUncertain, message: "Unconfirmed delivery.")
        XCTAssertEqual(session.items.count, 2)
        XCTAssertEqual(session.items.last?.text, "Message 1. Unconfirmed delivery.")
        XCTAssertEqual(session.items.last?.recoveryDiagnostic?.outcome, "deliveryUncertain")

        // Retiring/replacing the session makes membership stale; diagnostic recording must no-op.
        scope.replaceSessions([:])
        scope.submissions.recordInputDiagnostic(published.publication, outcome: .notDispatched, message: "Should be ignored.")
        XCTAssertEqual(session.items.count, 2)
    }

    func testPreWriteDeliveryRecoversUnwrittenRunAndDropsEmptyCancelledTurn() throws {
        let (scope, session, command) = boundFixture()
        let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
        guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
            return XCTFail("Expected claim")
        }
        defer { scope.submissions.release(claim) }

        let runID = UUID()
        var capturedReceipt: AgentSessionMessageDelivery.Receipt?
        var rejectedMessage: String?
        let row = AgentChatItem.user("First turn text", sequenceIndex: 0)
        let stopFence = AgentRunStartStopFence(session: session)
        let admission = scope.submissions.acceptCanonicalInputCore(
            row: row,
            claim: claim,
            stopFence: stopFence,
            registersLocalComposerOrigin: true,
            consumesPreparedAttachments: true,
            restorationDraftText: "First turn text",
            workflowMutationGeneration: nil,
            hostIsCurrent: { true },
            makePayload: { published, _ in published.publication.item.id },
            rejectedPresentation: { rejectedMessage = $0 },
            enqueue: { _, _, _, _, receipt in
                capturedReceipt = receipt
                return nil
            }
        )
        XCTAssertEqual(admission, .queued)
        XCTAssertEqual(session.items.count, 1)

        // Simulate a pre-write finalized cancelled turn with a runID on the empty response span.
        let requestAnchor = AgentTranscriptRequestAnchor(from: row)
        session.transcript.turns = [
            AgentTranscriptTurn(
                id: row.id,
                request: requestAnchor,
                responseSpans: [AgentTranscriptProviderResponseSpan(runID: runID, startedAt: row.timestamp)],
                retentionTier: .full,
                terminalState: .cancelled,
                startedAt: row.timestamp
            )
        ]
        session.runState = .cancelled

        let recorder = AgentRunStartOutcomeRecorder()
        let receipt = try XCTUnwrap(capturedReceipt)
        receipt.armPreWriteDelivery(stopFence: stopFence)
        recorder.preWriteDelivery = receipt
        let delivery = try XCTUnwrap(recorder.takePreWriteDelivery())
        XCTAssertTrue(recorder.hasTransferredPreWriteDelivery)
        XCTAssertNil(recorder.takePreWriteDelivery())

        let refusal = AgentSessionMessageDelivery.Receipt.unsentStartupMessage(
            providerDisplayName: "Antigravity"
        )
        XCTAssertTrue(delivery.recoverNotDispatched(for: session, message: refusal, unwrittenRunID: runID))
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(session.transcript.turns.isEmpty)
        XCTAssertEqual(session.runState, .idle)
        XCTAssertFalse(session.hasSentFirstMessage)
        XCTAssertEqual(session.draftText, "First turn text")
        XCTAssertEqual(rejectedMessage, refusal)
    }

    func testOnlyTheOriginalAcceptedTerminalCanRestoreAnUnwrittenMessage() throws {
        enum Completion: CaseIterable { case refused, rejected, successor, accepted }
        for completion in Completion.allCases {
            let (scope, session, command) = boundFixture()
            let writer = try XCTUnwrap(AgentSessionRuntimeStore.WriterReceipt(command))
            let runID = UUID()
            session.installRunID(runID)
            let ownership = session.beginRunAttempt(source: "test.prewrite")
            let revision = AgentRunTerminalCommitRevision(
                commitID: UUID(), ownership: ownership, terminalState: .cancelled,
                failureReason: nil, expectedRunID: runID, sourceItemsRevision: session.sourceItemsRevision,
                assistantDeltaFlushGeneration: 0, providerDrainGeneration: 0,
                mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
            )
            var receipt: AgentSessionMessageDelivery.Receipt?
            var restored: [UUID] = []
            let admission = scope.messageDelivery.submit(
                publicationFailure: "publication failed",
                publish: { runID },
                restoreWithRunID: { _, _, unwrittenID in
                    if let unwrittenID { restored.append(unwrittenID) }
                    return true
                },
                record: { _, _, _ in XCTFail("A stale callback must not write a diagnostic into another turn") },
                enqueue: { _, pending in receipt = pending
                    return nil
                },
                didEnqueue: { _ in }
            )
            XCTAssertEqual(admission, .queued)
            let delivery = try XCTUnwrap(receipt)
            delivery.armPreWriteDelivery(stopFence: AgentRunStartStopFence(session: session))
            XCTAssertTrue(delivery.preparePreWriteRecovery(for: session, eligible: true))
            XCTAssertTrue(session.endRunAttempt(ifCurrent: ownership, source: "test.prewrite"))
            session.runLifecycle.stageTerminalRevision(revision)
            session.runLifecycle.recordTerminalPublicationResult(
                completion == .rejected ? .rejected(reason: "stale publication") : .accepted(successorEpoch: nil)
            )
            if completion == .successor { _ = session.beginRunAttempt(source: "test.successor") }
            delivery.finishAfterFinalize(
                for: session, shouldRecover: true, providerDisplayName: "Claude",
                unwrittenRunID: runID, attemptID: ownership.attemptID, writer: writer,
                revision: completion == .refused ? nil : revision
            )
            XCTAssertEqual(restored, completion == .accepted ? [runID] : [], String(describing: completion))
            XCTAssertFalse(delivery.recoverNotDispatched(for: session, message: "late", unwrittenRunID: runID))
        }
    }

    func testPreWriteDeliveryIgnoresRecoveryAfterWriteConfirmationOrExplicitStop() throws {
        // 1. Confirming provider write seals the receipt irreversibly.
        do {
            let (scope, session, command) = boundFixture()
            let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
            guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
                return XCTFail("Expected claim")
            }
            defer { scope.submissions.release(claim) }
            var capturedReceipt: AgentSessionMessageDelivery.Receipt?
            let row = AgentChatItem.user("Written turn", sequenceIndex: 0)
            let stopFence = AgentRunStartStopFence(session: session)
            let admission = scope.submissions.acceptCanonicalInputCore(
                row: row, claim: claim, stopFence: stopFence,
                registersLocalComposerOrigin: true, consumesPreparedAttachments: true,
                restorationDraftText: "Written turn", workflowMutationGeneration: nil,
                hostIsCurrent: { true }, makePayload: { published, _ in published.publication.item.id },
                enqueue: { _, _, _, _, receipt in capturedReceipt = receipt
                    return nil
                }
            )
            XCTAssertEqual(admission, .queued)
            let delivery = try XCTUnwrap(capturedReceipt)
            delivery.armPreWriteDelivery(stopFence: stopFence)
            delivery.confirmWriteAttempted()
            XCTAssertFalse(delivery.recoverNotDispatched(for: session, message: "Should not recover", unwrittenRunID: UUID()))
            XCTAssertEqual(session.items.count, 1)
            XCTAssertTrue(session.draftText.isEmpty)
        }

        // 2. Explicit Stop prevents pre-write recovery and suppresses spurious diagnostics.
        do {
            let (scope, session, command) = boundFixture()
            let target = try XCTUnwrap(scope.submissions.programmaticTarget(command))
            guard case let .claimed(claim) = scope.submissions.claim(attempt(target), command: command) else {
                return XCTFail("Expected claim")
            }
            defer { scope.submissions.release(claim) }
            var capturedReceipt: AgentSessionMessageDelivery.Receipt?
            let row = AgentChatItem.user("Stopped turn", sequenceIndex: 0)
            let stopFence = AgentRunStartStopFence(session: session)
            let admission = scope.submissions.acceptCanonicalInputCore(
                row: row, claim: claim, stopFence: stopFence,
                registersLocalComposerOrigin: true, consumesPreparedAttachments: true,
                restorationDraftText: "Stopped turn", workflowMutationGeneration: nil,
                hostIsCurrent: { true }, makePayload: { published, _ in published.publication.item.id },
                enqueue: { _, _, _, _, receipt in capturedReceipt = receipt
                    return nil
                }
            )
            XCTAssertEqual(admission, .queued)
            let delivery = try XCTUnwrap(capturedReceipt)
            delivery.armPreWriteDelivery(stopFence: stopFence)
            session.stopState.invalidateScheduledStarts()
            XCTAssertFalse(delivery.canRecoverPreWrite(for: session))
            XCTAssertFalse(delivery.recoverNotDispatched(for: session, message: "Should not recover", unwrittenRunID: UUID()))
            XCTAssertEqual(session.items.count, 1)
            XCTAssertNil(session.items.last?.recoveryDiagnostic)
        }
    }
}
