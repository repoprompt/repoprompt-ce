import Foundation
@testable import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSecureStorage
import XCTest

/// Exercises Stop through the run-service terminal barrier and Claude attempt-lease cleanup.
/// A committed route is deliberately available to preserve: the Stop path must detach the
/// controller before the cancelled attempt decides whether its route can be reused.
@MainActor
final class AgentSessionLinkStopRouteCleanupTests: XCTestCase {
    private var retainedFixtures: [(AgentModeViewModel, WorkspaceManagerViewModel)] = []

    override func tearDown() {
        retainedFixtures.removeAll()
        super.tearDown()
    }

    func testOverseerStopRevokesReusedProcessRouteWithoutTouchingUnrelatedPolicy() async throws {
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
            name: "Stop route target", repoPaths: [], ephemeralFlag: true,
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
        // Stop targets an existing restored run, not an unfinished creation.
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(session.permitsBoundOperationAndSave)
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID, sessionID: sessionID, tabName: "Stop route target", isWindowClosing: false
        ))

        let stoppedRunID = UUID()
        let unrelatedRunID = UUID()
        let routes = StopRoutePolicyStore()
        await routes.installUnrelated(unrelatedRunID)
        session.runState = .running
        session.installRunID(stoppedRunID)
        let ownership = session.beginRunAttempt(source: "stop-route-reuse")
        session.claudeController = MonitorFakeNativeController()
        let lease = MCPBootstrapLease(
            spec: MCPBootstrapLeaseSpec(
                runID: stoppedRunID, gateID: UUID(), windowID: 1, tabID: tabID,
                clientName: "RepoPromptCE", restrictedTools: [], additionalTools: nil,
                oneShot: true, reason: "stop-route-reuse", ttl: 60,
                purpose: .agentModeRun, taskLabelKind: nil,
                allowsAgentExternalControlTools: false, requiresExpectedAgentPID: true
            ),
            policyInstaller: { spec in await routes.install(spec.runID) },
            expectedPIDPolicyArmer: { _ in true },
            policyClearer: { spec in await routes.revoke(spec.runID) },
            routeAuthorityResolver: { spec in await routes.committedRoute(for: spec.runID) }
        )
        let acquired = await lease.acquire()
        let routeInitiallyInstalled = await routes.contains(stoppedRunID)
        XCTAssertTrue(acquired)
        XCTAssertTrue(routeInitiallyInstalled)
        session.installRunAttemptTerminalResources(ownership: ownership) { _ in
            {
                await ClaudeIntegratedAgentModeRunner.cancelAttemptLease(
                    lease, session: session, runID: stoppedRunID
                )
            }
        }
        let observer = DomainAgentSessionLinkEndpointIdentity(
            windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let outcome = await viewModel.linkExecutionRuntime.agentSessionLinkPerformStop(
            to: candidate,
            request: AgentSessionLinkStopRequest(
                requestID: UUID(), linkID: UUID(), linkGeneration: 1,
                observerEndpoint: observer, observerDisplayName: "Overseer"
            ),
            liveness: { AgentSessionLinkSendLiveness(
                observerEndpointIsLive: true, targetEndpointIsLive: true,
                targetWindowIsClosing: false
            ) },
            commitAuthorization: { .committed },
            teardownDeadlineSeconds: 1,
            auditDeadlineSeconds: 1
        )
        guard case let .settled(receipt) = outcome else { return XCTFail("expected Stop receipt") }
        XCTAssertEqual(receipt.result, .stopped)
        XCTAssertEqual(receipt.teardownCompleted, true)
        XCTAssertEqual(session.runState, .cancelled)
        XCTAssertNil(session.claudeController, "Stop detaches the reused controller before attempt cleanup")
        let stoppedRouteRemains = await routes.hasRoute(stoppedRunID)
        let stoppedPolicyRemains = await routes.hasPolicy(stoppedRunID)
        let unrelatedRouteRemains = await routes.hasRoute(unrelatedRunID)
        let unrelatedPolicyRemains = await routes.hasPolicy(unrelatedRunID)
        let preservationChecks = await routes.preservationChecks
        let revocations = await routes.revocations
        XCTAssertFalse(stoppedRouteRemains, "stopped route must be gone")
        XCTAssertFalse(stoppedPolicyRemains, "stopped lease policy must be gone")
        XCTAssertTrue(unrelatedRouteRemains, "unrelated route remains")
        XCTAssertTrue(unrelatedPolicyRemains, "unrelated policy remains")
        XCTAssertEqual(preservationChecks, 0, "Stop must not enter preserved-route lookup")
        XCTAssertEqual(revocations, [stoppedRunID])
    }
}

private actor StopRoutePolicyStore {
    private var routes: Set<UUID> = []
    private var policies: Set<UUID> = []
    private(set) var preservationChecks = 0
    private(set) var revocations: [UUID] = []

    func installUnrelated(_ runID: UUID) {
        routes.insert(runID)
        policies.insert(runID)
    }

    func install(_ runID: UUID) {
        routes.insert(runID)
        policies.insert(runID)
    }

    func revoke(_ runID: UUID) {
        routes.remove(runID)
        policies.remove(runID)
        revocations.append(runID)
    }

    func committedRoute(for runID: UUID) -> MCPRunRouteAuthorityDecision {
        preservationChecks += 1
        return routes.contains(runID) ? .committed : .revocationFenced
    }

    func contains(_ runID: UUID) -> Bool {
        routes.contains(runID) && policies.contains(runID)
    }

    func hasRoute(_ runID: UUID) -> Bool {
        routes.contains(runID)
    }

    func hasPolicy(_ runID: UUID) -> Bool {
        policies.contains(runID)
    }
}

// MARK: - Deferred ACP transport recovery

@MainActor
final class ACPDeferredRouteRecoveryTests: XCTestCase {
    private enum Scenario { case dropped, absent, wrongPolicy, superseded, stoppedWithoutEvidence, openTool, promptInFlight }

    func testDroppedRouteCannotRetireControllerDuringPromptSettlement() async throws {
        try await exercise(.promptInFlight)
    }

    func testDroppedRouteCannotRetireControllerWithOpenNativeTool() async throws {
        try await exercise(.openTool)
    }

    func testExactDropReplacesBeforePromptWithFreshRunAndSameResumeID() async throws {
        try await exercise(.dropped)
    }

    func testNormalCleanupAndUnrelatedDropKeepWarmController() async throws {
        try await exercise(.absent)
        try await exercise(.wrongPolicy)
    }

    func testStopDuringNegativeRouteLookupPreventsReuseAndReplacement() async throws {
        try await exercise(.stoppedWithoutEvidence)
    }

    func testSuccessorDuringRouteProbeCannotBeReclaimed() async throws {
        try await exercise(.superseded)
    }

    /// Inject only the network observation. Use a real process, registration, controller probes,
    /// writer and one-shot resource handoff. Never install a server policy or open a socket.
    private func exercise(_ scenario: Scenario) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: ["ACP_LOAD": "1"])
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = try harness.makeBoundSession(agent: .antigravity)
        let command = try harness.startCommand(for: session)
        let writer = command.identity
        let owner = try XCTUnwrap(command.writer.scope.executableHost?.route)
        let runID = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        let receipt = MCPRunRoutingCleanupReceipt(
            managerIdentity: ObjectIdentifier(ServerNetworkManager.shared), policyID: UUID(), runID: runID,
            routeID: owner.identity.routeID, routingAuthorityGeneration: 42, routingWaitGeneration: UUID(), routeOwner: owner
        )
        func request(_ id: String?) -> ACPRunRequest {
            ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: id, attachments: [], taskLabelKind: nil)
        }
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request(nil), allowsProviderProcessLaunchForTesting: true)
        addTeardownBlock { await controller.shutdown() }
        await controller.setExpectedMCPRunID(runID)
        let installed = await controller.retainRoutingCleanup(receipt)
        XCTAssertTrue(installed)
        let identity = try await controller.bootstrap().providerSessionIdentity
        let resumeID = try XCTUnwrap(identity.loadSessionID ?? identity.runtimeSessionID)
        session.providerSessionID = resumeID
        session.acpController = controller
        receipt.markConsumed()
        let registration = await controller.routingProcessRegistration(includeCompletedTurn: true)
        let process = try XCTUnwrap(registration)
        let evidence = ACPDeferredRouteRecovery.Evidence(
            writer: writer, policyID: scenario == .wrongPolicy ? UUID() : receipt.policyID, providerPID: process.pid,
            route: .init(
                runID: runID, observerEndpoint: .init(
                    windowID: receipt.routeID, workspaceID: writer.workspaceID, tabID: session.tabID, sessionID: writer.sessionID,
                    persistentBindingGeneration: writer.restoration.bindingIdentity.generation,
                    bindingTransitionGeneration: writer.restoration.bindingTransitionGeneration
                ),
                connectionID: UUID(), routingAuthorityGeneration: receipt.routingAuthorityGeneration, connectionLifecycleGeneration: 1
            )
        )
        let barrier = AgentRunTerminalCommitBarrier()
        var probes = 0
        let settlement = TestReleaseFence()
        defer { settlement.release() }
        var prompt: Task<Void, Error>?
        let runner = ACPIntegratedAgentModeRunner(
            hooks: harness.hooks, terminalCommitBarrier: barrier, toolTrackingHooks: .noOp,
            antigravityHostIsDrained: { $0 == runID }, droppedTransport: { id in
                probes += 1
                XCTAssertEqual(id, runID)
                if scenario == .stoppedWithoutEvidence {
                    session.stopState.invalidateScheduledStarts()
                    return nil
                }
                if scenario == .superseded { _ = session.beginRunAttempt(source: "successor") }
                if scenario == .absent { return await ACPDeferredRouteRecovery.droppedTransport(runID: id) }
                if scenario == .promptInFlight {
                    prompt = Task {
                        try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "prior turn")) {
                            await settlement.enterAndWait()
                        }
                    }
                    let reached = await settlement.waitUntilEntered()
                    XCTAssertTrue(reached)
                }
                if scenario == .openTool {
                    await controller.handleNotification(method: "session/update", params: [
                        "sessionId": resumeID,
                        "update": ["sessionUpdate": "tool_call", "toolCallId": "spanning", "status": "running"]
                    ], inboundSequence: 1)
                    let inventory = await controller.antigravityToolInventory
                    XCTAssertEqual(inventory, .open)
                }
                return evidence
            }
        )
        var leases: [UUID] = []
        let startOutcome = AgentRunStartOutcomeRecorder()
        let prepared = await runner.prepareRun(
            tabID: session.tabID, session: session, origin: command, workspace: harness.workspace,
            initialUserMessage: "next", initialMessageForRun: "next", attachments: [], runRequest: request(resumeID),
            startOutcome: startOutcome,
            makeLease: { id in
                leases.append(id)
                return harness.makeLease(runID: id, tabID: session.tabID)
            }
        )
        XCTAssertEqual(probes, 1)
        switch scenario {
        case .promptInFlight:
            XCTAssertNil(prepared)
            XCTAssertTrue(leases.isEmpty)
            XCTAssertTrue(session.acpController === controller)
            XCTAssertEqual(session.runID, runID)
            XCTAssertEqual(startOutcome.outcome, .startFailed(message: ACPDeferredRouteRecovery.busyRefusal(for: .antigravity)))
            let live = await controller.hasLiveProviderSession
            XCTAssertTrue(live)
            settlement.release()
            let pending = try XCTUnwrap(prompt)
            try await pending.value
            let reusable = await controller.hasReusableSession
            XCTAssertTrue(reusable)
            XCTAssertEqual(provider.promptedMessages.count, 1)
            return
        case .superseded, .stoppedWithoutEvidence, .openTool:
            XCTAssertNil(prepared)
            let reusable = await controller.hasReusableSession
            XCTAssertTrue(reusable)
            XCTAssertTrue(leases.isEmpty)
            XCTAssertTrue(session.acpController === controller)
            XCTAssertEqual(session.runID, runID)
            XCTAssertTrue(provider.promptedMessages.isEmpty)
            if scenario == .openTool {
                XCTAssertEqual(startOutcome.outcome, .startFailed(message: ACPDeferredRouteRecovery.busyRefusal(for: .antigravity)))
                XCTAssertFalse(session.runState.isActive)
            }
            return
        case .absent, .wrongPolicy:
            XCTAssertNil(prepared)
            XCTAssertEqual(leases, [runID])
            XCTAssertTrue(session.acpController === controller)
        case .dropped:
            XCTAssertNil(session.acpController)
            let reusable = await controller.hasReusableSession
            XCTAssertFalse(reusable)
            XCTAssertTrue(provider.promptedMessages.isEmpty)
            XCTAssertEqual(leases, try [XCTUnwrap(session.runID)])
            XCTAssertNotEqual(session.runID, runID)
            guard case let .acpProvider(_, _, factory)? = prepared, factory.claimConstruction(),
                  case let .acpController(_, next, installation)? = await factory.accept(.success(provider)),
                  installation.claimConstruction() else { return XCTFail("Expected a fresh ACP resource handoff") }
            XCTAssertEqual(next.resumeSessionID, resumeID)
            let replacement = try ACPAgentSessionController(provider: provider, runRequest: next, allowsProviderProcessLaunchForTesting: true)
            addTeardownBlock { await replacement.shutdown() }
            _ = await installation.accept(.success(replacement))
            XCTAssertTrue(session.acpController === replacement)
        }
        let attempt = try XCTUnwrap(session.activeRunOwnership)
        let task = try XCTUnwrap(session.agentTask)
        await task.value
        await barrier.awaitTerminalTeardown(for: attempt, lifecycle: session.runLifecycle)
        XCTAssertEqual(session.runState, .completed)
        XCTAssertEqual(provider.promptedMessages.count, 1)
    }
}
