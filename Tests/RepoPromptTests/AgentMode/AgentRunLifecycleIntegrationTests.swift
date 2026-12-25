import AppKit
import Foundation
@testable import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptCodexProvider
import XCTest

final class AgentRunLifecycleIntegrationTests: XCTestCase {
    @MainActor
    func testSessionLivenessDoesNotCreateTranscriptOrContextBuilderLogRows() {
        let agentSession = AgentModeViewModel.TabSession(tabID: UUID())
        let agentOwnership = agentSession.beginRunAttempt(source: "test")
        agentSession.recordRunProgress(
            ownership: agentOwnership,
            kind: .heartbeat,
            stage: .running
        )
        XCTAssertTrue(agentSession.items.isEmpty)

        let contextBuilderSession = ContextBuilderAgentViewModel.TabSession(tabID: UUID())
        let contextOwnership = contextBuilderSession.beginRunAttempt(source: "test")
        contextBuilderSession.recordRunProgress(
            ownership: contextOwnership,
            kind: .providerEvent,
            stage: .running
        )
        let replacementOwnership = contextBuilderSession.beginRunAttempt(source: "test.replacement")
        XCTAssertFalse(contextBuilderSession.endRunAttempt(ifCurrent: contextOwnership, source: "test.staleCleanup"))
        XCTAssertEqual(contextBuilderSession.activeRunOwnership, replacementOwnership)
        XCTAssertTrue(contextBuilderSession.endRunAttempt(ifCurrent: replacementOwnership, source: "test.cleanup"))
        XCTAssertNil(contextBuilderSession.activeRunOwnership)
        XCTAssertTrue(contextBuilderSession.agentLog.isEmpty)
    }
}

final class HeadlessAgentConnectionGateDeadlineTests: XCTestCase {
    func testLeaseAcquireTimeoutFinalizesAsVisibleFailureNotCancel() {
        let timeout = MCPBootstrapLeaseAcquireFailureOutcome(timedOut: true)
        XCTAssertEqual(timeout.terminalState, .failed)
        XCTAssertEqual(timeout.errorText, HeadlessAgentConnectionAcquireTimeoutError().localizedDescription)

        let cancel = MCPBootstrapLeaseAcquireFailureOutcome(timedOut: false)
        XCTAssertEqual(cancel.terminalState, .cancelled)
        XCTAssertNil(cancel.errorText)
    }

    func testExpiredWaitRemovesOnlyWaiterAndPreservesOwner() async {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        let acquired = await gate.acquire(owner)
        XCTAssertTrue(acquired)
        let result = await gate.acquireWithDiagnostics(UUID(), deadline: .zero)
        XCTAssertFalse(result.acquired)
        XCTAssertTrue(result.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, owner)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.completeConnection(owner)
        let successor = await gate.acquire(UUID())
        XCTAssertTrue(successor)
        await gate.cancelAll()
    }

    func testClientDeadlineBoundsAnOccupiedGateAndRefusesExpiredIdleAcquisition() async {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        _ = await gate.acquire(owner)
        let cutoff = ContinuousClock.now + .milliseconds(20)
        let blocked = await gate.acquireWithDiagnostics(UUID(), deadline: .seconds(60), until: cutoff)
        XCTAssertFalse(blocked.acquired)
        XCTAssertTrue(blocked.timedOut)
        let held = await gate.snapshot()
        XCTAssertEqual(held.activeConnectionID, owner)
        XCTAssertEqual(held.queueDepth, 0)

        await gate.completeConnection(owner)
        let late = await gate.acquireWithDiagnostics(UUID(), until: cutoff)
        XCTAssertFalse(late.acquired)
        XCTAssertTrue(late.timedOut)
        let idle = await gate.snapshot()
        XCTAssertNil(idle.activeConnectionID)
        XCTAssertEqual(idle.queueDepth, 0)
    }

    func testCancellationDoesNotBecomeTimeoutOrReleaseOwner() async throws {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        _ = await gate.acquire(owner)
        let waiter = Task { await gate.acquireWithDiagnostics(UUID(), deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("gate waiter enqueued") {
            await gate.snapshot().queueDepth == 1
        }
        waiter.cancel()
        let result = await waiter.value
        XCTAssertFalse(result.acquired)
        XCTAssertFalse(result.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, owner)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.cancelAll()
    }

    func testReleaseHandsOffBeforeDeadlineAndClearsWaiter() async throws {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        let successor = UUID()
        _ = await gate.acquire(owner)
        let waiter = Task { await gate.acquireWithDiagnostics(successor, deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("gate waiter enqueued") {
            await gate.snapshot().queueDepth == 1
        }
        await gate.completeConnection(owner)
        let result = await waiter.value
        XCTAssertTrue(result.acquired)
        XCTAssertFalse(result.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, successor)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.cancelAll()
    }

    func testCancelledHandoffWakesNextWaiterWithoutWaitingForDeadline() async throws {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        let successor = UUID()
        _ = await gate.acquire(owner)
        let first = Task { await gate.acquireWithDiagnostics(UUID(), deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("first gate waiter enqueued") {
            await gate.snapshot().queueDepth == 1
        }
        let second = Task { await gate.acquireWithDiagnostics(successor, deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("second gate waiter enqueued") {
            await gate.snapshot().queueDepth == 2
        }
        // Both operations run in one actor turn, before the first waiter can reclaim it.
        await gate.debugCompleteConnectionAndCancelWaiter(owner, waiter: first)
        let cancelled = await first.value
        let acquired = await second.value
        XCTAssertFalse(cancelled.acquired)
        XCTAssertFalse(cancelled.timedOut)
        XCTAssertTrue(acquired.acquired)
        XCTAssertFalse(acquired.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, successor)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.cancelAll()
    }
}

// MARK: - Manual agent reconnect

@MainActor
final class AgentReconnectTests: XCTestCase {
    private struct Fixture {
        let vm: AgentModeViewModel
        let workspace: WorkspaceManagerViewModel
        let session: AgentTabSession

        @MainActor
        func action() throws -> AgentReconnectAction? {
            let workspaceID = try XCTUnwrap(workspace.activeWorkspaceID)
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            return AgentReconnectAction.resolve(in: vm, tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID) { true }
        }
    }

    private func fixture(_ agent: AgentProviderKind) throws -> Fixture {
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        let tabID = UUID()
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: tabID, name: "Reconnect")
        let session = vm.session(for: tabID)
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        _ = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        _ = vm.runService
        return Fixture(vm: vm, workspace: workspace, session: session)
    }

    func testTitlebarOffersReconnectOnlyForLiveControllerAndDisablesItWhileBusy() throws {
        let f = try fixture(.claudeCode)
        let target = try AgentChatOptionsMenuTarget(
            windowID: 1, workspaceID: XCTUnwrap(f.workspace.activeWorkspaceID), tabID: f.session.tabID,
            agentSessionID: f.session.activeAgentSessionID, tabName: "T1"
        )
        let actions = AgentChatOptionsMenuActions(
            togglePin: { _ in }, rename: { _ in }, stash: { _ in }, copyHandoffPrompt: { _ in },
            copySessionID: { _ in }, delete: { _ in }, reconnect: { _ in try? f.action() }
        )
        func item() -> NSMenuItem? {
            AgentChatOptionsMenuPresenter.makeMenu(snapshot: .init(target: target, isPinned: false), actions: actions)
                .item(withTitle: "Reconnect Agent")
        }
        XCTAssertNil(item())
        f.session.claudeController = MonitorFakeNativeController()
        XCTAssertEqual(item()?.isEnabled, true)
        f.session.runState = .running
        XCTAssertEqual(item()?.isEnabled, false)
    }

    func testClaudeReconnectPreservesBindingTranscriptDraftOversightAndLatestResumeIdentity() async throws {
        let f = try fixture(.claudeCode)
        let session = f.session
        let controller = MonitorFakeNativeController()
        session.claudeController = controller
        session.providerSessionID = "earlier"
        session.appendItem(.assistant("previous answer", sequenceIndex: session.nextSequenceIndex))
        let rows = session.items.map(\.id)
        f.vm.storeDraftText(for: session.tabID, "unfinished")
        let peer = UUID()
        session.oversight.autoWakeTargetSessionIDs = [peer]
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(f.vm, tabID: session.tabID)
        let action = try XCTUnwrap(f.action())
        await controller.setTurnInFlight(true)
        let refused = await action.reconnect()
        XCTAssertFalse(refused)
        XCTAssertTrue(session.claudeController === controller)
        await controller.setTurnInFlight(false)
        let accepted = await action.reconnect()
        XCTAssertTrue(accepted)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 1)
        XCTAssertNil(session.claudeController)
        XCTAssertNil(session.runID)
        XCTAssertEqual(session.providerSessionID, "monitor-native-session")
        XCTAssertEqual(session.runState, .completed)
        XCTAssertEqual(session.items.map(\.id), rows)
        XCTAssertEqual(session.draftText, "unfinished")
        XCTAssertEqual(session.oversight.autoWakeTargetSessionIDs, [peer])
        XCTAssertEqual(try AgentSessionLinkEndpointTestSupport.endpoint(f.vm, tabID: session.tabID), endpoint)
        XCTAssertNil(try f.action())
    }

    func testStaleMenuCannotCancelQueuedWorkSteeringOrReplacement() async throws {
        let f = try fixture(.claudeCode)
        let session = f.session
        let original = MonitorFakeNativeController()
        session.claudeController = original
        let action = try XCTUnwrap(f.action())
        XCTAssertTrue(action.isEnabled)
        let runID = session.runID
        session.pendingInstructions = [.providerOnly("queued")]
        let queued = await action.reconnect()
        XCTAssertFalse(queued)
        XCTAssertEqual(session.pendingInstructions.count, 1)
        session.pendingInstructions = []
        session.pendingClaudeSteeringInstructions = [.init(
            id: UUID(), targetRunID: runID, targetRunAttemptID: nil, providerText: "steer", attachments: [],
            taggedFileAttachments: [], draftText: "steer", optimisticUserItemID: nil, createdAt: Date()
        )]
        let steering = await action.reconnect()
        XCTAssertFalse(steering)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
        session.pendingClaudeSteeringInstructions = []
        let successor = MonitorFakeNativeController()
        session.claudeController = successor
        let stale = await action.reconnect()
        XCTAssertFalse(stale)
        XCTAssertTrue(session.claudeController === successor)
        XCTAssertEqual(session.runID, runID)
        let shutdowns = await original.shutdownCount
        XCTAssertEqual(shutdowns, 0)
    }

    func testCodexRechecksWorkAfterProbeAndSerializesConcurrentClicks() async throws {
        let f = try fixture(.codexExec)
        let session = f.session
        let controller = ReconnectCodexController()
        defer { controller.probe.release() }
        session.codexController = controller
        session.codexConversationID = "thread"
        session.codexRolloutPath = "/rollout"
        let action = try XCTUnwrap(f.action())
        let first = Task { await action.reconnect() }
        guard await controller.probe.waitUntilEntered() else { return XCTFail("Missing provider idle probe") }
        let duplicate = await action.reconnect()
        XCTAssertFalse(duplicate)
        session.mcpFollowUpRunPending = true
        controller.probe.release()
        let raced = await first.value
        XCTAssertFalse(raced)
        XCTAssertTrue(session.codexController === controller)
        XCTAssertEqual(controller.recorder.events, ["probe"])
        session.mcpFollowUpRunPending = false
        let accepted = await action.reconnect()
        XCTAssertTrue(accepted)
        XCTAssertEqual(controller.recorder.events, ["probe", "probe", "shutdown"])
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.runID)
        XCTAssertTrue(session.codexNeedsReconnect)
        XCTAssertEqual(session.codexConversationID, "thread")
        XCTAssertEqual(session.codexRolloutPath, "/rollout")
    }

    func testACPReconnectClosesLiveTransportWithoutLosingLoadIDOrSendingPrompt() async throws {
        let f = try fixture(.antigravity)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let promptLog = directory.appendingPathComponent("prompts.jsonl")
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: ["ACP_PROMPT_LOG": promptLog.path])
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
        addTeardownBlock { await controller.shutdown() }
        let identity = try await controller.bootstrap().providerSessionIdentity
        let session = f.session
        session.acpController = controller
        let loadID = try XCTUnwrap(identity.loadSessionID ?? identity.runtimeSessionID)
        session.providerSessionID = loadID
        let action = try XCTUnwrap(f.action())
        session.pendingACPSteeringInstructions = [.init(
            id: UUID(), targetRunID: session.runID, targetRunAttemptID: nil, providerText: "later", attachments: [],
            taggedFileAttachments: [], draftText: "later", optimisticUserItemID: nil, createdAt: Date()
        )]
        let refused = await action.reconnect()
        XCTAssertFalse(refused)
        let live = await controller.hasReusableSession
        XCTAssertTrue(live)
        session.pendingACPSteeringInstructions = []
        let runID = session.runID
        await controller.handlePermissionRequest(id: .int(7), params: [
            "sessionId": loadID, "toolCall": ["toolCallId": "late", "status": "completed"]
        ])
        let duringPermission = await action.reconnect()
        XCTAssertFalse(duringPermission)
        XCTAssertTrue(session.acpController === controller)
        XCTAssertEqual(session.runID, runID)
        let remaining = await controller.permissionStorageKeyByApprovalID.count
        XCTAssertEqual(remaining, 1)
        await controller.cancelPendingPermissionRequestsLocally()
        let accepted = await action.reconnect()
        XCTAssertTrue(accepted)
        let stillLive = await controller.hasReusableSession
        XCTAssertFalse(stillLive)
        XCTAssertNil(session.acpController)
        XCTAssertNil(session.runID)
        XCTAssertEqual(session.providerSessionID, loadID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: promptLog.path))
    }
}

private final class ReconnectCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    let probe = TestReleaseFence()
    let recorder = LifecycleRecorder()
    var events: AsyncStream<CodexNativeSessionController.Event> {
        AsyncStream { $0.finish() }
    }

    func readThreadSnapshot(includeTurns _: Bool, timeout _: TimeInterval?) async throws -> CodexNativeSessionController.ThreadSnapshot {
        recorder.record("probe")
        if recorder.events.count == 1 { await probe.enterAndWait() }
        return .init(conversationID: "thread", rolloutPath: nil, model: nil, reasoningEffort: nil, runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil)
    }

    func shutdown() async {
        recorder.record("shutdown")
    }
}
