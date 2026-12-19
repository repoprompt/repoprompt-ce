import Foundation
import RepoPromptAgentRuntime
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import XCTest

@MainActor
final class AgentSessionLinkStopTransactionTests: XCTestCase {
    private struct Fixture {
        let viewModel: AgentModeViewModel
        let tabID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
    }

    private var retainedFixtures: [(AgentModeViewModel, WorkspaceManagerViewModel)] = []

    override func tearDown() {
        retainedFixtures.removeAll()
        super.tearDown()
    }

    private func makeFixture() throws -> Fixture {
        let tabID = UUID()
        let files = WorkspaceFilesViewModel()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys, loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: files, apiSettingsViewModel: api, windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: files, promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Stop target", repoPaths: [], ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)], activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retainedFixtures.append((viewModel, manager))
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).json")
        }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        // Stop owns cancellation, not creation. Start this fixture at an explicitly restored binding.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "Stop target", isWindowClosing: false
        ))
        return Fixture(viewModel: viewModel, tabID: tabID, session: session, candidate: candidate)
    }

    private func stop(
        _ fixture: Fixture,
        teardownDeadlineSeconds: TimeInterval = 1,
        auditDeadlineSeconds: TimeInterval = 1,
        deadlineSleep: (@MainActor (TimeInterval) async -> Void)? = nil,
        beforeCleanupTask: @escaping @MainActor () -> Void = {},
        commitAuthorization: @escaping @MainActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkStopTransactionOutcome {
        let observer = DomainAgentSessionLinkEndpointIdentity(
            windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        return await fixture.viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: fixture.candidate,
            request: AgentSessionLinkStopRequest(
                requestID: UUID(), linkID: UUID(), linkGeneration: 1,
                observerEndpoint: observer, observerDisplayName: "Overseer"
            ),
            liveness: { AgentSessionLinkSendLiveness(
                observerEndpointIsLive: true, targetEndpointIsLive: true,
                targetWindowIsClosing: false
            ) },
            queueHasCommittedDrain: { false },
            withdrawInbound: { true },
            commitAuthorization: commitAuthorization,
            teardownDeadlineSeconds: teardownDeadlineSeconds,
            auditDeadlineSeconds: auditDeadlineSeconds,
            deadlineSleep: deadlineSleep ?? { seconds in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            },
            beforeCleanupTask: beforeCleanupTask
        )
    }

    func testRetainedScopeOwnsExecutionWithoutRetainingItsPresenter() async throws {
        var retainedScope: AgentSessionRuntimeStore.Scope?
        weak var presenter: AgentModeViewModel?
        weak var scope: AgentSessionRuntimeStore.Scope?
        weak var execution: AgentModeRunService?
        func prepareRetainedScope() async throws {
            let fixture = try makeFixture()
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: fixture.candidate.sessionID) else {
                throw AgentSessionRuntimeStore.CommandRejection.staleWriter
            }
            scope = writer.scope
            execution = writer.scope.execution
            presenter = fixture.viewModel
            await fixture.viewModel.prepareForWindowClose()
            // Close cancels presentation, but its final persistence timer can still retain the
            // originating scope. Join that exact task; cancellation alone is not a drain receipt.
            let pendingSave = fixture.session.saveDebounceTask
            pendingSave?.cancel()
            await pendingSave?.value
            fixture.session.saveDebounceTask = nil
            retainedFixtures.removeAll()
            retainedScope = writer.scope
        }
        try await prepareRetainedScope()
        XCTAssertNil(presenter, "runtime execution must not retain its presentation adapter")
        XCTAssertNotNil(execution)
        XCTAssertTrue(retainedScope?.execution === execution)
        retainedScope = nil
        XCTAssertNil(scope)
        XCTAssertNil(execution)
    }

    func testClaimedStopKeepsExactExecutionAndWriterThroughRetirement() async throws {
        let fixture = try makeFixture()
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: fixture.candidate.sessionID) else {
            return XCTFail("Expected the exact runtime writer")
        }
        XCTAssertTrue(writer.scope.execution === fixture.viewModel.test_initializeRunService())
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "retiring-stop-writer")
        let outcome = await stop(fixture, beforeCleanupTask: {
            writer.scope.beginRetirement()
            XCTAssertTrue(writer.isCurrent)
            XCTAssertEqual(writer.query()?.commandRejection, .retiring)
            XCTAssertFalse(writer.scope.releaseWriterClaimsAfterDrain(), "claimed Stop still owns teardown and its audit")
        })
        guard case let .settled(receipt) = outcome else { return XCTFail("Expected a Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.auditStatus, .persisted)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.pendingStopEffects.isEmpty)
        XCTAssertTrue(writer.isCurrent)
        XCTAssertTrue(writer.scope.releaseWriterClaimsAfterDrain())
        XCTAssertFalse(writer.isCurrent)
    }

    func testIdleTargetRetainsNoopWithoutRowOrMutation() async throws {
        let fixture = try makeFixture()
        let before = fixture.session.items.count
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(receipt.stopRequested, false)
        XCTAssertNil(receipt.targetItemID)
        XCTAssertEqual(fixture.session.items.count, before)
        XCTAssertEqual(fixture.session.runState, .idle)
    }

    func testSelfCompactHoldRejectsStopBeforeAndAfterAuthorizationWithoutMutation() async throws {
        for holdAtCommit in [false, true] {
            let fixture = try makeFixture()
            let hold = AgentSelfCompactState(active: AgentSelfCompactAttempt(
                idempotencyKey: "stop-hold", note: "Continue the current task.", phase: .acpSettling
            ))
            if !holdAtCommit { fixture.session.selfCompactState = hold }
            let generation = fixture.session.stopState.cancellationGeneration
            let before = fixture.session.items
            var authorizationCount = 0
            let outcome = await stop(fixture, commitAuthorization: {
                authorizationCount += 1
                fixture.session.selfCompactState = hold
                return .committed
            })
            XCTAssertEqual(outcome, .blocked(.targetBusy))
            XCTAssertEqual(authorizationCount, holdAtCommit ? 1 : 0)
            XCTAssertEqual(fixture.session.stopState.cancellationGeneration, generation)
            XCTAssertEqual(fixture.session.selfCompactState, hold)
            XCTAssertEqual(fixture.session.items, before)
            XCTAssertEqual(fixture.session.runState, .idle)
        }
    }

    func testParkedSelfCompactNoteDoesNotBlockIdleStopOrSpendTheNote() async throws {
        let fixture = try makeFixture()
        let parked = AgentSelfCompactState(active: AgentSelfCompactAttempt(
            idempotencyKey: "stop-parked", note: "Continue the current task.", phase: .parked
        ))
        fixture.session.selfCompactState = parked
        guard case let .settled(receipt) = await stop(fixture) else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.session.selfCompactState, parked)
    }

    func testManagedStopEndsTheOriginatingTurnThatScheduledSelfCompaction() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        let runID = UUID()
        fixture.session.installRunID(runID)
        let ownership = fixture.session.beginRunAttempt(source: "self-compact-stop-test")
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let owner = AgentSelfCompactOwner(
            windowID: 1, workspaceID: UUID(), tabID: fixture.tabID, sessionID: binding.sessionID,
            persistentBindingGeneration: binding.generation,
            bindingTransitionGeneration: fixture.session.bindingTransitionGeneration,
            runID: runID, runAttemptID: ownership.attemptID
        )
        fixture.session.selfCompactState = AgentSelfCompactState(active: AgentSelfCompactAttempt(
            idempotencyKey: "stop-origin", note: "Continue the current task.", owner: owner
        ))
        XCTAssertTrue(fixture.session.selfCompactState.blocksOverseerDelivery)

        guard case let .settled(receipt) = await stop(fixture) else { return XCTFail("Stop was refused") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        // A non-completed originating terminal cancels the request instead of compacting.
        try await AsyncTestWait.waitUntil("stopped origin cancels the scheduled request") {
            fixture.session.selfCompactState.active == nil
        }
        XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .cancelled)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.noteDelivery, .notSent)
    }

    func testManagedStopEndsAContinuationTurnWhoseNoteSendStarted() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "self-compact-note-stop-test")
        var attempt = AgentSelfCompactAttempt(
            idempotencyKey: "stop-note", note: "Continue the current task.", phase: .dispatchingNote
        )
        attempt.compactTurnSucceeded = true
        attempt.noteDispatchStarted = true
        let sent = AgentSelfCompactState(active: attempt)
        fixture.session.selfCompactState = sent

        guard case let .settled(receipt) = await stop(fixture) else { return XCTFail("Stop was refused") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        // Stop never spends or rewrites the one-shot note; its provider seam settles it.
        XCTAssertEqual(fixture.session.selfCompactState, sent)
    }

    func testHeldWakeCannotDispatchAfterIdleStop() async throws {
        let fixture = try makeFixture()
        let heldFence = AgentRunStartStopFence(session: fixture.session)
        let wakeID = UUID()
        fixture.session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: wakeID, observerEndpoint: fixture.candidate.domainEndpoint,
            queueEpoch: nil, queueRevision: 0, wakeFingerprint: nil,
            admissionBasis: .periodic, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .preparingDispatch,
            task: nil, stopFence: heldFence
        )
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertFalse(heldFence.permitsStart(of: fixture.session))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)
        ), "the held wake must never reach a provider call")
    }

    func testIdleStopInvalidatesUnmodeledDeferredStartFence() async throws {
        let fixture = try makeFixture()
        let deferredFence = AgentRunStartStopFence(session: fixture.session)
        guard case let .settled(receipt) = await stop(fixture) else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertFalse(deferredFence.permitsStart(of: fixture.session))
    }

    func testManagedStopGateSuppressesPublishedSendReadiness() throws {
        let fixture = try makeFixture()
        func snapshot() -> DomainAgentSessionObservationSnapshot {
            AgentSessionLinkObservationProjection.observationSnapshot(
                for: fixture.session, candidate: fixture.candidate, subagentCounts: (running: 0, finished: 0)
            )
        }
        XCTAssertTrue(snapshot().idleForSend)
        XCTAssertTrue(snapshot().board.sendBlockers.isEmpty)
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let stopID = UUID()
        XCTAssertTrue(fixture.session.stopState.claimManagedStop(id: stopID, binding: binding))
        XCTAssertFalse(snapshot().idleForSend, "poll/wait must not report sendable while Stop owns the target")
        XCTAssertEqual(snapshot().board.sendBlockers, ["stop_in_progress"])
        XCTAssertTrue(fixture.session.stopState.releaseManagedStop(id: stopID, binding: binding))
        XCTAssertTrue(snapshot().idleForSend)
        XCTAssertTrue(snapshot().board.sendBlockers.isEmpty)
    }

    func testCancellingPresentedSteerPreservesExistingRunAndRestoresOnlyOnce() async throws {
        let fixture = try makeFixture()
        let vm = fixture.viewModel
        fixture.session.installRunID(UUID())
        let ownership = fixture.session.beginRunAttempt(source: "existing-steer-target")
        fixture.session.runState = .running
        vm.storeDraftText(for: fixture.tabID, "unsent steer")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "unsent steer")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else { return XCTFail("Expected presented steer") }
        let stopGeneration = fixture.session.stopState.cancellationGeneration
        vm.storeDraftText(for: fixture.tabID, "new typing")
        await vm.cancelPresentedComposerSubmission(id: attempt.id)
        XCTAssertTrue(claim.cancellation.isWithdrawn)
        XCTAssertEqual(fixture.session.stopState.cancellationGeneration, stopGeneration)
        XCTAssertEqual(fixture.session.activeRunOwnership, ownership)
        XCTAssertEqual(fixture.session.runState, .running)
        XCTAssertEqual(fixture.session.draftText, "unsent steer\nnew typing")
        guard case .blocked = await vm.executePresentedComposerSubmitAttempt(text: "unsent steer", claim: claim) else { return XCTFail("Cancelled steer dispatched") }
        XCTAssertEqual(fixture.session.draftText, "unsent steer\nnew typing")
        XCTAssertTrue(fixture.session.items.isEmpty)
        fixture.session.runState = .cancelled
    }

    func testManagedStopWithdrawsPresentedComposerButWaitsForItsProducer() async throws {
        let fixture = try makeFixture()
        let vm = fixture.viewModel
        vm.storeDraftText(for: fixture.tabID, "unsent draft")
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "unsent draft")
        guard case let .claimed(claim) = vm.claimComposerSubmitForImmediatePresentation(attempt) else { return XCTFail("Expected presented claim") }
        XCTAssertTrue(claim.cancellation.beginExecution())
        XCTAssertEqual(vm.composerRunCancelTarget(tabID: fixture.tabID)?.expectedPendingComposerAttemptID, attempt.id)
        vm.storeDraftText(for: fixture.tabID, "new typing")
        let producerGate = AgentSessionLinkStopSignal<Void>()
        let producer = Task {
            await producerGate.value()
            vm.releaseComposerSubmitClaim(claim)
        }
        let stopping = Task { await stop(fixture, teardownDeadlineSeconds: 60) }
        try await AsyncTestWait.waitUntil("composer withdrawn by managed Stop") { claim.cancellation.isWithdrawn }
        XCTAssertEqual(fixture.session.draftText, "unsent draft\nnew typing")
        XCTAssertNil(vm.ui.composer.pendingSubmissions[attempt.id])
        XCTAssertNil(fixture.session.activeRunOwnership)
        XCTAssertNil(fixture.session.lastTerminalCommitRevision)
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertFalse(vm.linkExecutionRuntime.pendingStopEffects.isEmpty)
        producerGate.finish(())
        await producer.value
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("Expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.teardownCompleted, true)
        XCTAssertEqual(receipt.resultingRunState, "pending_start_withdrawn")
        XCTAssertEqual(fixture.session.draftText, "unsent draft\nnew typing")
        XCTAssertTrue(vm.linkExecutionRuntime.pendingStopEffects.isEmpty)
    }

    func testPendingComposerStopTimeoutDoesNotAcknowledgeProducerDrain() async throws {
        let fixture = try makeFixture()
        let vm = fixture.viewModel
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        guard case let .claimed(claim) = vm.claimComposerSubmitAttempt(attempt) else { return XCTFail("Expected claim") }
        let deadline = AgentSessionLinkStopSignal<Void>()
        let stopping = Task { await stop(fixture, deadlineSleep: { _ in await deadline.value() }) }
        try await AsyncTestWait.waitUntil("composer withdrawn before deadline") { claim.cancellation.isWithdrawn }
        deadline.finish(())
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("Expected timed-out receipt") }
        XCTAssertEqual(receipt.result, .stopFailed)
        XCTAssertEqual(receipt.teardownCompleted, false)
        XCTAssertFalse(claim.cancellation.isFinalized)
        XCTAssertFalse(vm.linkExecutionRuntime.pendingStopEffects.isEmpty)
        let runtime = vm.linkExecutionRuntime
        let sibling = AgentTabSession(tabID: UUID())
        let siblingGate = TestReleaseFence(name: "sibling Stop effect")
        let siblingEffectID = UUID()
        let siblingEffect = Task { [sibling] in
            await siblingGate.enterAndWait()
            runtime.pendingStopEffects[siblingEffectID] = nil
            withExtendedLifetime(sibling) {}
        }
        runtime.pendingStopEffects[siblingEffectID] = .init(sessionIdentity: ObjectIdentifier(sibling), task: siblingEffect)
        addTeardownBlock { @MainActor in
            siblingGate.release()
            vm.releaseComposerSubmitClaim(claim)
            await runtime.drainPendingStopEffects()
        }
        guard await siblingGate.waitUntilEntered() else { return }
        let replacement = AgentTabSession(tabID: fixture.session.tabID)
        try replacement.installPersistentSessionBinding(XCTUnwrap(fixture.session.persistentSessionBindingIdentity))
        let replacementJoined = expectation(description: "replacement has no Stop producers")
        var replacementFinished = false
        let replacementWaiter = Task {
            await runtime.drainPendingStopEffects(for: replacement)
            replacementFinished = true
            replacementJoined.fulfill()
        }
        await fulfillment(of: [replacementJoined], timeout: 3)
        guard replacementFinished else {
            siblingGate.release()
            vm.releaseComposerSubmitClaim(claim)
            await replacementWaiter.value
            return
        }
        XCTAssertFalse(claim.cancellation.isFinalized, "A same-ID replacement must not join the original producer")
        var drained = false
        let entered = expectation(description: "exact Stop join entered")
        let completed = expectation(description: "target Stop joined without sibling")
        let waiter = Task {
            entered.fulfill()
            await runtime.drainPendingStopEffects(for: fixture.session)
            drained = true
            completed.fulfill()
        }
        waiter.cancel()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(drained, "Cancellation of the waiter cannot acknowledge producer drain")
        vm.releaseComposerSubmitClaim(claim)
        await fulfillment(of: [completed], timeout: 3)
        if !drained { siblingGate.release() }
        await waiter.value
        XCTAssertTrue(drained)
        XCTAssertEqual(Set(runtime.pendingStopEffects.keys), [siblingEffectID], "The target joins without waiting for its sibling")
        XCTAssertNil(fixture.session.activeRunAttemptID)
        siblingGate.release()
        await runtime.drainPendingStopEffects()
        XCTAssertTrue(runtime.pendingStopEffects.isEmpty)
    }

    func testPendingStartWithdrawsWithoutSyntheticTerminalRun() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .completed
        fixture.session.mcpFollowUpRunPending = true
        fixture.session.pendingInstructions = ["the user's queued instruction"]
        fixture.session.pendingClaudeSteeringInstructions = [
            .init(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil,
                providerText: "local queued steer", attachments: [], taggedFileAttachments: [],
                draftText: "local queued steer", optimisticUserItemID: nil, createdAt: Date()
            )
        ]
        let beforeRevision = fixture.session.lastTerminalCommitRevision
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertEqual(fixture.session.runState, .completed)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, beforeRevision)
        XCTAssertEqual(fixture.session.items.count(where: { $0.text == AgentChatItem.overseerRunStoppedText }), 1)
    }

    func testManagedPendingContentIsDroppedNotRestoredAsUserDraft() async throws {
        let fixture = try makeFixture()
        fixture.viewModel.storeDraftText(for: fixture.tabID, "the user's own draft")
        fixture.session.mcpFollowUpRunPending = true
        fixture.session.pendingInstructions = [.providerOnly(AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: UUID(), sourceName: "Overseer", linkID: UUID(),
            linkGeneration: 1, message: "overseer-only", framing: .management
        ))]
        fixture.session.pendingClaudeSteeringInstructions = [
            .init(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil,
                providerText: "overseer-only", attachments: [], taggedFileAttachments: [],
                draftText: "", optimisticUserItemID: nil, createdAt: Date()
            )
        ]
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.tabID), "the user's own draft")
        XCTAssertFalse(fixture.viewModel.draftRuntime.text(for: fixture.tabID).contains("overseer-only"))
        XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
    }

    func testActiveRunUsesCancellationSpineAndAttributedFactRow() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "overseer-stop-test")
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        XCTAssertTrue(receipt.teardownCompleted == true)
        XCTAssertEqual(fixture.session.items.count(where: { $0.text == AgentChatItem.overseerRunStoppedText }), 1)
    }

    func testTimedOutOldBindingGateDoesNotWedgeStopAfterInPlaceRebind() async throws {
        let fixture = try makeFixture()
        let oldBinding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let oldStopID = UUID()
        XCTAssertTrue(fixture.session.stopState.claimManagedStop(id: oldStopID, binding: oldBinding))
        fixture.session.stopState.markCleanupStarted(id: oldStopID, binding: oldBinding)
        fixture.session.stopState.test_ageManagedStopClaim(by: 31)
        fixture.session.installPersistentSessionBinding(
            AgentPersistentSessionBindingIdentity(
                tabID: fixture.tabID, sessionID: fixture.candidate.sessionID,
                workspaceID: fixture.candidate.workspaceID
            )
        )
        XCTAssertFalse(fixture.session.permitsBoundOperationAndSave, "The old binding's hydration must not transfer to its successor")
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(fixture.session.permitsBoundOperationAndSave, "Stop targets the explicitly restored successor")
        let reboundCandidate = try XCTUnwrap(fixture.viewModel.agentSessionLinkCandidate(
            tabID: fixture.tabID, sessionID: fixture.candidate.sessionID,
            tabName: "Stop target", isWindowClosing: false
        ))
        let rebound = Fixture(
            viewModel: fixture.viewModel, tabID: fixture.tabID,
            session: fixture.session, candidate: reboundCandidate
        )
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "rebound-managed-stop")
        let outcome = await stop(rebound)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertFalse(fixture.session.stopState.releaseManagedStop(id: oldStopID, binding: oldBinding))
    }

    func testSuccessfulStopRetainsResultWhenAuditSaveFails() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "stop-save-failure")
        fixture.viewModel.test_setAgentSessionSaver { _, _, _ in
            throw NSError(domain: "StopAuditFailure", code: 1)
        }
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.auditStatus, .failed)
        let rendered = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(receipt), targetSessionID: fixture.candidate.sessionID
        )
        XCTAssertNotNil(rendered.objectValue?["warning"]?.stringValue)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        XCTAssertEqual(fixture.session.items.count(where: { $0.text == AgentChatItem.overseerRunStoppedText }), 1)
    }

    func testTeardownReleasedBeforeDeadlineReturnsStoppedWithCompletedCleanup() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        let ownership = fixture.session.beginRunAttempt(source: "stop-teardown-before-deadline")
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let deadline = AgentSessionLinkStopSignal<Void>()
        fixture.session.installRunAttemptTerminalResources(ownership: ownership) { _ in
            {
                entered.finish(())
                await release.value()
            }
        }
        addTeardownBlock {
            release.finish(())
            deadline.finish(())
        }

        let stopping = Task {
            await self.stop(fixture, teardownDeadlineSeconds: 30, deadlineSleep: { seconds in
                if seconds == 30 {
                    await deadline.value()
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }
            })
        }
        await entered.value()
        release.finish(())
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.teardownCompleted, true)
        XCTAssertEqual(receipt.auditStatus, .persisted)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        deadline.finish(())
    }

    func testTeardownDeadlineReportsStoppedAndKeepsExecutingCleanupClaimed() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        let ownership = fixture.session.beginRunAttempt(source: "stop-teardown-after-deadline")
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let deadline = AgentSessionLinkStopSignal<Void>()
        fixture.session.installRunAttemptTerminalResources(ownership: ownership) { _ in
            {
                entered.finish(())
                await release.value()
            }
        }
        addTeardownBlock {
            release.finish(())
            deadline.finish(())
        }

        let stopping = Task {
            await self.stop(fixture, teardownDeadlineSeconds: 30, deadlineSleep: { seconds in
                if seconds == 30 {
                    await deadline.value()
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }
            })
        }
        await entered.value()
        deadline.finish(())
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("expected receipt") }
        // The cancellation was published, so the run is stopped; only local teardown is pending.
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertNil(receipt.failureReason)
        XCTAssertEqual(receipt.teardownCompleted, false)
        XCTAssertEqual(receipt.auditStatus, .unknown)
        let rendered = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(receipt), targetSessionID: fixture.candidate.sessionID
        )
        XCTAssertEqual(rendered.objectValue?["result"]?.stringValue, "stopped")
        XCTAssertNotNil(rendered.objectValue?["warning"]?.stringValue)
        XCTAssertNil(rendered.objectValue?["reason"])
        XCTAssertEqual(fixture.session.runState, .cancelled)
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        XCTAssertEqual(fixture.session.stopState.activeManagedStopID, receipt.requestID)
        XCTAssertTrue(fixture.session.stopState.isStopping(binding: binding))
        XCTAssertFalse(
            fixture.session.stopState.forceRetireUnclaimedStop(binding: binding),
            "deadline must not mark already-started teardown unclaimed"
        )
        XCTAssertFalse(AgentRunStartStopFence(session: fixture.session).permitsStart(of: fixture.session))
        let overlappingStop = await stop(fixture)
        XCTAssertEqual(overlappingStop, .blocked(.targetBusy), "executing cleanup must retain its fence")
        release.finish(())
        try await AsyncTestWait.waitUntil("late teardown releases the stop gate") {
            fixture.session.stopState.activeManagedStopID == nil
        }
        XCTAssertNil(fixture.session.stopState.activeManagedStopBinding)
        XCTAssertTrue(AgentRunStartStopFence(session: fixture.session).permitsStart(of: fixture.session))
        XCTAssertTrue(AgentSessionLinkObservationProjection.sendBlockers(AgentSessionLinkObservationProjection.sendReadinessInputs(
            session: fixture.session, candidate: fixture.candidate,
            status: AgentSessionLinkObservationProjection.linkStatus(for: fixture.session, pendingInteraction: nil)
        )).isEmpty)

        fixture.session.mcpFollowUpRunPending = true
        fixture.session.pendingInstructions = ["new work after timed-out Stop"]
        guard case let .settled(nextReceipt) = await stop(fixture) else { return XCTFail("next Stop was wedged") }
        XCTAssertEqual(nextReceipt.result, .stopped)
        XCTAssertEqual(nextReceipt.resultingRunState, "pending_start_withdrawn")
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
    }

    func testSecondUserStopRetiresStartedTimedOutTeardownGate() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        let ownership = fixture.session.beginRunAttempt(source: "started-wedged-stop")
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let deadline = AgentSessionLinkStopSignal<Void>()
        fixture.session.installRunAttemptTerminalResources(ownership: ownership) { _ in
            {
                entered.finish(())
                await release.value()
            }
        }
        addTeardownBlock {
            release.finish(())
            deadline.finish(())
        }
        let stopping = Task {
            await self.stop(fixture, teardownDeadlineSeconds: 30, deadlineSleep: { seconds in
                if seconds == 30 { await deadline.value() }
            })
        }
        await entered.value()
        deadline.finish(())
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.teardownCompleted, false)
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        XCTAssertTrue(fixture.session.stopState.isStopping(binding: binding))
        fixture.session.stopState.test_ageManagedStopClaim(by: 31)
        await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
        XCTAssertFalse(fixture.session.stopState.isStopping(binding: binding))
        release.finish(())
        XCTAssertFalse(fixture.session.stopState.isStopping(binding: binding), "late cleanup cannot reclaim the gate")
    }

    /// The composer Stop button targets the run it rendered and is refused once that run
    /// settled; it must still recover a wedged managed-Stop gate after the deadline, and never
    /// before it while cleanup is executing.
    func testComposerStopTargetRetiresTimedOutTeardownGateOnlyAfterDeadline() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        let ownership = fixture.session.beginRunAttempt(source: "composer-stop-wedged")
        let renderedTarget = AgentRunCancelTarget(
            tabID: fixture.tabID,
            expectedRunID: fixture.session.runID,
            expectedActiveAgentSessionID: fixture.session.activeAgentSessionID,
            expectedRunAttemptID: ownership.attemptID,
            expectedPendingUserInputReceipt: nil
        )
        let entered = AgentSessionLinkStopSignal<Void>()
        let release = AgentSessionLinkStopSignal<Void>()
        let deadline = AgentSessionLinkStopSignal<Void>()
        fixture.session.installRunAttemptTerminalResources(ownership: ownership) { _ in
            {
                entered.finish(())
                await release.value()
            }
        }
        addTeardownBlock {
            release.finish(())
            deadline.finish(())
        }
        let stopping = Task {
            await self.stop(fixture, teardownDeadlineSeconds: 30, deadlineSleep: { seconds in
                if seconds == 30 { await deadline.value() }
            })
        }
        await entered.value()
        deadline.finish(())
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)

        let earlyRouted = await fixture.viewModel.cancelAgentRun(target: renderedTarget)
        XCTAssertFalse(earlyRouted, "a settled run refuses the stale rendered target")
        XCTAssertTrue(
            fixture.session.stopState.isStopping(binding: binding),
            "executing cleanup inside its deadline keeps the gate"
        )

        fixture.session.stopState.test_ageManagedStopClaim(by: 31)
        let lateRouted = await fixture.viewModel.cancelAgentRun(target: renderedTarget)
        XCTAssertFalse(lateRouted)
        XCTAssertFalse(fixture.session.stopState.isStopping(binding: binding))
        XCTAssertNil(fixture.session.stopState.activeManagedStopID)
        XCTAssertTrue(AgentRunStartStopFence(session: fixture.session).permitsStart(of: fixture.session))

        release.finish(())
        XCTAssertFalse(fixture.session.stopState.isStopping(binding: binding), "late cleanup cannot reclaim the gate")
    }

    func testParkedInputCancelRefusesReusedRequestIDFromReplacementTransport() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .waitingForUser
        fixture.session.installRunID(UUID())
        let ownership = fixture.session.beginRunAttempt(source: "parked-input-reconnect")
        let original = CodexServerRequestReceipt.fixture(.int(42), generation: 1)
        let successor = CodexServerRequestReceipt.fixture(.int(42), generation: 2)
        fixture.session.pendingUserInputRequest = .init(
            receipt: successor, method: "item/tool/requestUserInput", threadID: "thread", turnID: "turn", itemID: "item", questions: []
        )
        let target = AgentRunCancelTarget(
            tabID: fixture.tabID, expectedRunID: fixture.session.runID,
            expectedActiveAgentSessionID: fixture.session.activeAgentSessionID,
            expectedRunAttemptID: ownership.attemptID, expectedPendingUserInputReceipt: original
        )
        let accepted = await fixture.viewModel.cancelAgentRun(target: target)
        XCTAssertFalse(accepted, "A reused wire ID cannot authorize an old card to stop the successor")
        XCTAssertEqual(fixture.session.pendingUserInputRequest?.receipt, successor)
        XCTAssertEqual(fixture.session.activeRunAttemptID, ownership.attemptID)
        XCTAssertEqual(fixture.session.runState, .waitingForUser)
    }

    func testAuditRebindDuringSaveCannotClaimOriginalRowPersisted() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "stop-audit-rebind")
        fixture.viewModel.test_setAgentSessionSaver { agentSession, _, _ in
            if agentSession.toLiveItems().contains(where: { $0.text == AgentChatItem.overseerRunStoppedText }) {
                XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(
                    sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
                ))
            }
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString).json")
        }
        let outcome = await stop(fixture)
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.auditStatus, .failed)
    }

    func testAuditDeadlineRetainsUnknownWithoutRepeatingCancellation() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "stop-save-timeout")
        let saveEntered = AgentSessionLinkStopSignal<Void>()
        let saveRelease = AgentSessionLinkStopSignal<Void>()
        let deadline = AgentSessionLinkStopSignal<Void>()
        fixture.viewModel.test_setAgentSessionSaver { _, _, _ in
            saveEntered.finish(())
            await saveRelease.value()
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString).json")
        }
        addTeardownBlock {
            saveRelease.finish(())
            deadline.finish(())
        }
        let stopping = Task {
            await self.stop(fixture, auditDeadlineSeconds: 5, deadlineSleep: { seconds in
                if seconds == 5 {
                    await deadline.value()
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }
            })
        }
        await saveEntered.value()
        deadline.finish(())
        guard case let .settled(receipt) = await stopping.value else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.auditStatus, .unknown)
        let rendered = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(receipt), targetSessionID: fixture.candidate.sessionID
        )
        XCTAssertNotNil(rendered.objectValue?["warning"]?.stringValue)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        XCTAssertEqual(fixture.session.items.count(where: { $0.text == AgentChatItem.overseerRunStoppedText }), 1)
        saveRelease.finish(())
    }

    func testSecondUserStopForceRetiresUnclaimedTerminalGate() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "wedged-stop-gate")
        guard case .settled = await stop(fixture) else { return XCTFail("expected Stop receipt") }
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let wedgedID = UUID()
        XCTAssertTrue(fixture.session.stopState.claimManagedStop(id: wedgedID, binding: binding))
        // Model the deadline winning before cleanup gets its first MainActor turn.
        fixture.session.stopState.markCleanupUnclaimedIfNeverStarted(id: wedgedID, binding: binding)
        XCTAssertEqual(fixture.session.stopState.activeManagedStopID, wedgedID)
        XCTAssertFalse(AgentRunStartStopFence(session: fixture.session).permitsStart(of: fixture.session))
        let foreignBinding = AgentPersistentSessionBindingIdentity(
            tabID: fixture.tabID, sessionID: UUID()
        )
        XCTAssertFalse(fixture.session.stopState.forceRetireUnclaimedStop(binding: foreignBinding))
        XCTAssertTrue(fixture.session.stopState.isStopping(binding: binding))
        await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
        XCTAssertNil(fixture.session.stopState.activeManagedStopID)
        XCTAssertNil(fixture.session.stopState.activeManagedStopBinding)
        XCTAssertTrue(AgentRunStartStopFence(session: fixture.session).permitsStart(of: fixture.session))
        fixture.session.mcpFollowUpRunPending = true
        fixture.session.pendingInstructions = ["new work after never-started cleanup recovery"]
        guard case let .settled(receipt) = await stop(fixture) else { return XCTFail("next Stop was wedged") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.resultingRunState, "pending_start_withdrawn")
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
    }

    func testCleanupDeadlineNeverUnclaimsAnExecutingTeardown() throws {
        let fixture = try makeFixture()
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let stopID = UUID()
        XCTAssertTrue(fixture.session.stopState.claimManagedStop(id: stopID, binding: binding))
        fixture.session.stopState.markCleanupStarted(id: stopID, binding: binding)
        fixture.session.stopState.markCleanupUnclaimedIfNeverStarted(id: stopID, binding: binding)
        XCTAssertTrue(fixture.session.stopState.isStopping(binding: binding))
        XCTAssertFalse(fixture.session.stopState.forceRetireUnclaimedStop(binding: binding))
        XCTAssertTrue(fixture.session.stopState.releaseManagedStop(id: stopID, binding: binding))
    }

    func testLocalStopWithdrawsQueuesAfterRealCompletedTerminalRevision() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "completed-before-local-stop")
        await fixture.viewModel.runService.test_publishNaturalCompletion(fixture.session)
        let revision = try XCTUnwrap(fixture.session.lastTerminalCommitRevision)
        XCTAssertEqual(revision.terminalState, .completed)
        fixture.session.pendingInstructions = ["queued local follow-up"]
        fixture.session.pendingClaudeSteeringInstructions = [
            .init(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil,
                providerText: "queued Claude steer", attachments: [], taggedFileAttachments: [],
                draftText: "queued Claude steer", optimisticUserItemID: nil, createdAt: Date()
            )
        ]
        fixture.session.pendingNonCodexUserInputTokenQueue = [111]
        await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingACPSteeringInstructions.isEmpty)
        XCTAssertTrue(fixture.session.pendingNonCodexUserInputTokenQueue.isEmpty)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision, revision)
    }

    func testNaturalCompletionAfterCancellationAdmissionSettlesNotRunning() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "natural-completion-after-admission")
        fixture.viewModel.runService.testBeforeCancellationCommit = { session in
            await fixture.viewModel.runService.test_publishNaturalCompletion(session)
        }
        defer { fixture.viewModel.runService.testBeforeCancellationCommit = nil }
        guard case let .settled(receipt) = await stop(fixture) else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(receipt.stopRequested, true)
        XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.terminalState, .completed)
        XCTAssertFalse(fixture.session.items.contains(where: { $0.text == AgentChatItem.overseerRunStoppedText }))
    }

    func testClaimLostBeforeCancellationReportsTargetChanged() async throws {
        for heldOracleDrain in [false, true] {
            let fixture = try makeFixture()
            fixture.session.runState = .running
            fixture.session.installRunID(UUID())
            _ = fixture.session.beginRunAttempt(source: "target-changed-before-task-entry")
            let releaseOracle = AgentSessionLinkStopSignal<Void>()
            let cleanupEntered = AgentSessionLinkStopSignal<Void>()
            defer { releaseOracle.finish(()) }
            if heldOracleDrain {
                fixture.session.oracleBackgroundDrain = Task { await releaseOracle.value() }
            }
            let outcome = await stop(fixture, teardownDeadlineSeconds: heldOracleDrain ? 0 : 1, deadlineSleep: { _ in
                // The deadline may win only after cleanup owns the claim; otherwise the
                // never-started-task recovery could hide an unbounded Oracle join.
                await cleanupEntered.value()
            }, beforeCleanupTask: {
                fixture.session.installRunID(UUID())
                cleanupEntered.finish(())
            })
            guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
            XCTAssertEqual(receipt.result, .stopFailed)
            XCTAssertEqual(receipt.failureReason, .targetChanged)
            XCTAssertEqual(receipt.stopRequested, false)
            if heldOracleDrain {
                try await AsyncTestWait.waitUntil("bounded Oracle waiter releases managed Stop claim", timeout: 1) {
                    !fixture.session.stopState.isStopping(binding: fixture.session.persistentSessionBindingIdentity)
                }
                XCTAssertNotNil(fixture.session.oracleBackgroundDrain, "A timeout must retain the cleanup ticket")
                releaseOracle.finish(())
                await fixture.session.oracleBackgroundDrain?.value
            }
        }
    }

    func testTerminalReplacementBeforeCleanupCannotMasqueradeAsNaturalCompletion() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "captured-before-terminal-rebind")
        let outcome = await stop(fixture, beforeCleanupTask: {
            fixture.session.installPersistentSessionBinding(
                AgentPersistentSessionBindingIdentity(tabID: fixture.tabID, sessionID: UUID())
            )
            fixture.session.installRunID(UUID())
            _ = fixture.session.beginRunAttempt(source: "terminal-replacement")
            fixture.session.runState = .completed
        })
        guard case let .settled(receipt) = outcome else { return XCTFail("expected retained receipt") }
        XCTAssertEqual(receipt.result, .stopFailed)
        XCTAssertEqual(receipt.failureReason, .targetChanged)
        XCTAssertEqual(receipt.stopRequested, false)
        XCTAssertNil(receipt.resultingRunState)
        XCTAssertNil(receipt.targetItemID)
        XCTAssertEqual(fixture.session.runState, .completed)
        XCTAssertFalse(fixture.session.items.contains(where: { $0.text == AgentChatItem.overseerRunStoppedText }))
        let rendered = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(receipt), targetSessionID: fixture.candidate.sessionID
        )
        fixture.session.runState = .failed
        let replay = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(receipt), targetSessionID: fixture.candidate.sessionID
        )
        XCTAssertEqual(replay, rendered, "retained receipt must not resample replacement state")
    }

    func testNaturalCompletionBeforeTaskEntryIsNoopWithoutAttribution() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .running
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "natural-completion-race")
        fixture.session.mcpFollowUpRunPending = true
        fixture.session.pendingInstructions = ["held local follow-up"]
        let heldFence = AgentRunStartStopFence(session: fixture.session)
        let outcome = await stop(fixture, beforeCleanupTask: {
            fixture.session.runState = .completed
        })
        guard case let .settled(receipt) = outcome else { return XCTFail("expected receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(receipt.stopRequested, false)
        XCTAssertNil(receipt.targetItemID)
        XCTAssertFalse(heldFence.permitsStart(of: fixture.session))
        XCTAssertFalse(fixture.session.mcpFollowUpRunPending)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        XCTAssertTrue(fixture.session.items.allSatisfy { $0.text != AgentChatItem.overseerRunStoppedText })
    }

    func testClaudeAttachmentRestartRejectsInPlaceRebindDuringSuspension() async throws {
        let fixture = try makeFixture()
        fixture.session.runState = .waitingForUser
        fixture.session.installRunID(UUID())
        _ = fixture.session.beginRunAttempt(source: "claude-attachment-restart")
        let reachedRestart = AgentSessionLinkStopSignal<Void>()
        let releaseRestart = AgentSessionLinkStopSignal<Void>()
        let finishedRestart = AgentSessionLinkStopSignal<Void>()
        addTeardownBlock { releaseRestart.finish(()) }
        fixture.viewModel.test_afterClaudeAttachmentSelfCancel = {
            reachedRestart.finish(())
            await releaseRestart.value()
        }
        fixture.viewModel.test_claudeAttachmentRestartFinished = { finishedRestart.finish(()) }
        defer {
            fixture.viewModel.test_afterClaudeAttachmentSelfCancel = nil
            fixture.viewModel.test_claudeAttachmentRestartFinished = nil
        }
        let attachment = AgentFileAttachment(source: .url("https://example.test/old-image.png"))
        guard case .submitted = fixture.viewModel.test_submitWaitingClaudeAttachment(
            session: fixture.session, text: "old binding text", attachment: attachment
        ) else { return XCTFail("expected scheduled attachment restart") }
        await reachedRestart.value()
        let replacementBinding = AgentPersistentSessionBindingIdentity(
            tabID: fixture.tabID, sessionID: fixture.candidate.sessionID
        )
        fixture.session.installPersistentSessionBinding(replacementBinding)
        fixture.viewModel.storeDraftText(for: fixture.tabID, "replacement draft")
        let replacement = AgentFileAttachment(source: .url("https://example.invalid/new-draft.png"))
        fixture.session.pendingFileAttachments = [replacement]
        releaseRestart.finish(())
        await finishedRestart.value()
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.tabID), "replacement draft")
        XCTAssertEqual(fixture.session.pendingFileAttachments, [replacement])
        XCTAssertNotEqual(fixture.session.runState, .running)
    }

    func testHydrationDeferredSubmissionNeverRestoresIntoReplacementSession() async throws {
        let fixture = try makeFixture()
        let originalWriter = try XCTUnwrap(fixture.viewModel.runtimeCommand(sessionID: fixture.candidate.sessionID)).writer
        let heldFence = AgentRunStartStopFence(session: fixture.session)
        let replacement = AgentTabSession(tabID: fixture.tabID)
        replacement.hasLoadedPersistedState = true
        replacement.testInstallPersistentSessionBinding(sessionID: UUID())
        fixture.viewModel.test_replaceSessionForDeferredHydration(tabID: fixture.tabID, with: replacement)
        fixture.viewModel.storeDraftText(for: fixture.tabID, "replacement draft")

        await fixture.viewModel.submitUserTurnAfterHydration(
            tabID: fixture.tabID, originalWriter: originalWriter, trimmedText: "old session draft",
            attachmentsToSend: [], taggedFilesToSend: [], activeWorkflow: nil,
            stopFence: heldFence
        )
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.tabID), "replacement draft")
        XCTAssertTrue(replacement.pendingFileAttachments.isEmpty)
        XCTAssertTrue(replacement.pendingTaggedFileAttachments.isEmpty)
    }

    func testPermanentStopFenceLossDoesNotRenderAsRetryableBusy() throws {
        for failure in [AgentSessionLinkSendFailure.endpointInvalidated, .linkRevoked, .managementRevoked, .shuttingDown] {
            XCTAssertThrowsError(try AgentSessionLinkMCPToolService.stopOutcomeValue(
                .blocked(failure), targetSessionID: UUID()
            ))
        }
        let busy = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .blocked(.targetBusy), targetSessionID: UUID()
        )
        XCTAssertEqual(busy.objectValue?["result"]?.stringValue, "target_busy")
    }

    func testIndeterminateStopRendersNonRetryableFailure() throws {
        let rendered = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .indeterminate, targetSessionID: UUID()
        )
        XCTAssertEqual(rendered.objectValue?["result"]?.stringValue, "stop_failed")
        XCTAssertEqual(rendered.objectValue?["reason"]?.stringValue, "cancellation_unconfirmed")
        XCTAssertEqual(rendered.objectValue?["retryable"], .bool(false))
    }

    func testPureAdmissionSelectsActiveWaitingAndPendingStart() {
        for waiting in [AgentSessionRunState.running, .waitingForUser, .waitingForQuestion, .waitingForApproval] {
            var snapshot = AgentSessionLinkDeliveryReadiness.Snapshot.ready
            snapshot.runStateIsActive = waiting.isActive
            snapshot.hasWaitingPrompt = waiting == .waitingForUser
            XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .activeRun)
        }
        var pending = AgentSessionLinkDeliveryReadiness.Snapshot.ready
        pending.mcpFollowUpRunPending = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(pending), .pendingStart)
        pending.mcpFollowUpRunPending = false
        pending.pendingInstructionCount = 1
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(pending), .pendingStart)
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(.ready), .notRunning)
    }

    func testBusyAndLifecycleRefusalsTakePrecedence() {
        var snapshot = AgentSessionLinkDeliveryReadiness.Snapshot.ready
        snapshot.runStateIsActive = true
        snapshot.terminalCommitInProgress = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(.targetBusy))
        snapshot.terminalCommitInProgress = false
        snapshot.stopInProgress = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(.targetBusy))
        snapshot.stopInProgress = false
        // Overseer delivery holds do not refuse Stop by themselves; only an unsent RepoPrompt-owned
        // self-compaction dispatch does.
        snapshot.pendingSelfCompact = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .activeRun)
        snapshot.selfCompactBlocksManagedStop = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(.targetBusy))
        snapshot.pendingSelfCompact = false
        snapshot.selfCompactBlocksManagedStop = false
        snapshot.hasLoadedPersistedState = false
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(.targetLoading))
        snapshot.endpointMatchesGrant = false
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(.endpointInvalidated))
    }

    func testManagedStopRequiresAuthoritativeRestorationEvenForAnActiveRun() throws {
        var snapshot = AgentSessionLinkDeliveryReadiness.Snapshot.ready
        snapshot.runStateIsActive = true
        let token = try XCTUnwrap(snapshot.restorationReadiness.bindingToken)
        let states: [(AgentSessionRestorationReadiness, AgentSessionLinkSendFailure)] = [
            (.pending(token), .targetLoading),
            (.creating(token, .init(workspaceID: UUID(), ownerID: UUID(), phase: .preparing)), .targetCreationIncomplete),
            (
                .creating(token, .init(
                    workspaceID: UUID(), ownerID: UUID(),
                    phase: .readyToPersist(configurationStamp: Data("configured payload".utf8))
                )),
                .targetCreationIncomplete
            ),
            (.terminal(token, .missingPayload), .targetRestoreUnavailable),
            (.terminal(token, .loadFailed), .targetRestoreUnavailable)
        ]
        for (readiness, failure) in states {
            snapshot.restorationReadiness = readiness
            XCTAssertTrue(snapshot.hasLoadedPersistedState)
            XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(failure))
        }
        snapshot.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .activeRun)
    }

    func testInteractionIsNotABlockerAndUnsentDraftIsNotInSnapshot() {
        var snapshot = AgentSessionLinkDeliveryReadiness.Snapshot.ready
        snapshot.runStateIsActive = true
        snapshot.hasPendingApproval = true
        snapshot.hasPendingAskUser = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .activeRun)
    }
}
