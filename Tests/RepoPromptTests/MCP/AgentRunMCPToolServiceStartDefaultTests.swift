import Foundation
import MCP
import os
import RepoPromptAgentRuntime
@testable import RepoPromptApp
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentRunMCPToolServiceStartDefaultTests: XCTestCase {
    func testInheritedRestrictiveCodexSettingsRemainRestrictive() throws {
        let suiteName = "AgentRunMCPToolServiceStartDefaultTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)
        AgentModePermissionPreferences.setSubagentPermissionPolicy(.inheritProviderSettings, defaults: defaults)
        CodexAgentToolPreferences.setPermissionLevel(.readOnly, defaults: defaults)
        CodexAgentToolPreferences.setBashToolEnabled(false, defaults: defaults)
        let service = makeBindingService(defaults: defaults)

        let profile = service.permissionProfileForMCPActivation(isSubagent: true, provider: .codex)
        let snapshot = service.controlsBinding(
            selectedAgent: .codexExec,
            permissionProfile: profile,
            isSubagent: true,
            externallyManagedReason: nil
        )

        XCTAssertEqual(profile, .userConfigured)
        XCTAssertEqual(snapshot.permission.displayName, CodexAgentToolPreferences.PermissionLevel.readOnly.displayName)
        XCTAssertEqual(snapshot.runtimePermission.codexSandboxMode, .readOnly)
        XCTAssertEqual(snapshot.runtimePermission.codexApprovalReviewer, .user)
        XCTAssertEqual(snapshot.codexTools?.bashToolEnabled, false)
        XCTAssertFalse(profile.codexBashToolEnabled(userConfigured: false))
        XCTAssertFalse(profile.codexSuppressesThirdPartyMCPServers)
    }

    func testCustomRestrictiveCodexOverrideWinsOverSafeManagedDefaults() throws {
        let suiteName = "AgentRunMCPToolServiceStartDefaultTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)
        AgentModePermissionPreferences.setSubagentPermissionPolicy(.custom, defaults: defaults)
        AgentModePermissionPreferences.setProviderSubagentPermissionLevel(
            .codex(.readOnly),
            for: .codex,
            defaults: defaults
        )
        CodexAgentToolPreferences.setBashToolEnabled(false, defaults: defaults)
        let service = makeBindingService(defaults: defaults)

        let profile = service.permissionProfileForMCPActivation(isSubagent: true, provider: .codex)
        let snapshot = service.controlsBinding(
            selectedAgent: .codexExec,
            permissionProfile: profile,
            isSubagent: true,
            externallyManagedReason: nil
        )

        XCTAssertEqual(profile, .providerOverride(.codex(.readOnly)))
        XCTAssertEqual(snapshot.permission.displayName, CodexAgentToolPreferences.PermissionLevel.readOnly.displayName)
        XCTAssertEqual(snapshot.runtimePermission.codexSandboxMode, .readOnly)
        XCTAssertEqual(snapshot.runtimePermission.codexApprovalReviewer, .user)
        XCTAssertEqual(snapshot.codexTools?.bashToolEnabled, false)
        XCTAssertFalse(profile.codexBashToolEnabled(userConfigured: false))
        XCTAssertFalse(profile.codexSuppressesThirdPartyMCPServers)
    }

    func testSubagentPolicyStorageFailureUsesCodexSafeManagedSnapshot() throws {
        let suiteName = "AgentRunMCPToolServiceStartDefaultTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)
        let secureStore = AgentPermissionSecureStore(
            secureStrings: FakeSecurePlainStringStore.failing(),
            notificationCenter: NotificationCenter()
        )
        let service = makeBindingService(defaults: defaults, secureStore: secureStore)

        let profile = service.permissionProfileForMCPActivation(isSubagent: true, provider: .codex)
        let snapshot = service.controlsBinding(
            selectedAgent: .codexExec,
            permissionProfile: profile,
            isSubagent: true,
            externallyManagedReason: nil
        )

        XCTAssertEqual(profile, .mcpSafeDefaults)
        XCTAssertEqual(snapshot.permission.displayName, CodexAgentToolPreferences.PermissionLevel.autoReview.displayName)
        XCTAssertEqual(snapshot.runtimePermission.codexApprovalReviewer, .autoReview)
        XCTAssertEqual(snapshot.codexTools?.bashToolEnabled, true)
        XCTAssertEqual(snapshot.codexTools?.mcpServerStatesByNormalizedName["external-tools"], false)
        XCTAssertTrue(profile.codexBashToolEnabled(userConfigured: false))
        XCTAssertTrue(profile.codexSuppressesThirdPartyMCPServers)
        XCTAssertEqual(secureStore.diagnostic(for: .subagent)?.kind, .keychainInteractionNotAllowed)
    }

    func testExplicitTargetTabWithOmittedModelIDPreservesCurrentSelection() {
        let targetTabID = UUID()

        XCTAssertNil(AgentRunMCPToolService.defaultTaskLabelForStart(resolvedTabID: targetTabID))
    }

    func testWorkflowDefaultDoesNotOverridePairForUntargetedStart() {
        XCTAssertEqual(AgentWorkflow.oracleExport.defaultTaskLabelKind, .explore)

        let defaultLabel = AgentRunMCPToolService.defaultTaskLabelForStart(
            resolvedTabID: nil,
            workflow: AgentWorkflow.oracleExport.definition
        )

        XCTAssertEqual(defaultLabel, .pair)
    }

    func testRouterOwnedStartKeepsRoleSemanticsWithoutResolvingChildModelPin() {
        XCTAssertEqual(
            AgentRunMCPToolService.taskLabelKindForRouterOwnedStart(
                requestedModelID: nil,
                defaultTaskLabel: .pair
            ),
            .pair
        )
        XCTAssertEqual(
            AgentRunMCPToolService.taskLabelKindForRouterOwnedStart(
                requestedModelID: "explore",
                defaultTaskLabel: .pair
            ),
            .explore
        )
        XCTAssertNil(
            AgentRunMCPToolService.taskLabelKindForRouterOwnedStart(
                requestedModelID: "claudeCode:unavailable-stale-model",
                defaultTaskLabel: .pair
            )
        )
    }

    func testExplicitModelAndParameterPinsBypassModelRouter() {
        XCTAssertTrue(AgentRunMCPToolService.shouldRouteModelForStart(
            requestedModelID: nil,
            hasExplicitModelParameters: false
        ))
        XCTAssertTrue(AgentRunMCPToolService.shouldRouteModelForStart(
            requestedModelID: "engineer",
            hasExplicitModelParameters: false
        ))
        XCTAssertFalse(AgentRunMCPToolService.shouldRouteModelForStart(
            requestedModelID: "codexExec:gpt-6-sol-xhigh",
            hasExplicitModelParameters: false
        ))
        XCTAssertFalse(AgentRunMCPToolService.shouldRouteModelForStart(
            requestedModelID: "devin:swe-2",
            hasExplicitModelParameters: false
        ))
        XCTAssertFalse(AgentRunMCPToolService.shouldRouteModelForStart(
            requestedModelID: "engineer",
            hasExplicitModelParameters: true
        ))
        XCTAssertFalse(AgentRunMCPToolService.shouldRouteModelForStart(
            requestedModelID: nil,
            hasExplicitModelParameters: true
        ))
    }

    private func makeBindingService(
        defaults: UserDefaults,
        secureStore: AgentPermissionSecureStore? = nil
    ) -> AgentModeProviderBindingService {
        AgentModeProviderBindingService(
            preferences: AgentProviderPreferenceSnapshotStore(
                defaults: defaults,
                securePermissions: secureStore,
                codexMCPServerEntries: {
                    [
                        MCPIntegrationHelper.CodexServerEntry(
                            rawName: "external-tools",
                            normalizedName: "external-tools",
                            cliPathComponent: "external-tools"
                        )
                    ]
                }
            )
        )
    }
}

final class MCPToolIdleWaitTests: XCTestCase {
    @MainActor
    func testRuntimeTrackingIsTokenOwnedAndIdleIsNotASideEffectDrain() async throws {
        let runtime = MCPToolExecutionRuntime()
        let runID = UUID(), connectionID = UUID(), otherConnectionID = UUID()
        let first = UUID(), second = UUID(), connectionOnly = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: [UUID]())
        var publications = 0
        runtime.didChange = { publications += 1 }
        runtime.registerToolExecution(executionID: first, runID: runID, connectionID: connectionID, toolName: "same_tool") {
            cancelled.withLock { $0.append(first) }
        }
        runtime.registerToolExecution(executionID: second, runID: runID, connectionID: otherConnectionID, toolName: "same_tool") {
            cancelled.withLock { $0.append(second) }
        }
        runtime.registerToolExecution(executionID: connectionOnly, runID: nil, connectionID: connectionID, toolName: "control_tool") {
            cancelled.withLock { $0.append(connectionOnly) }
        }
        XCTAssertEqual(runtime.executionIDs(connectionID: connectionID), [first, connectionOnly])
        for id in runtime.executionIDs(connectionID: connectionID) {
            XCTAssertTrue(runtime.cancelToolExecution(executionID: id, reason: "disconnect"))
        }
        XCTAssertEqual(Set(cancelled.withLock { $0 }), [first, connectionOnly])
        XCTAssertTrue(runtime.hasActiveToolExecutions(runID: runID))
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 1)
        XCTAssertEqual(runtime.executionIDs(connectionID: otherConnectionID), [second])
        XCTAssertFalse(runtime.cancelToolExecution(executionID: first, reason: "duplicate"))
        runtime.unregisterToolExecution(executionID: first)
        XCTAssertEqual(publications, 5)
        runtime.didChange = nil // Optional presentation detachment must not affect tracking.
        XCTAssertEqual(runtime.cancelActiveToolsForRun(runID: runID), 1)
        XCTAssertEqual(cancelled.withLock { $0.last }, second)
        XCTAssertEqual(runtime.activeExecutionCount, 0)
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 0)
        try await runtime.awaitNoActiveToolExecutions(runID: runID)
        // The cancel closure only requested cancellation; no external effect completion was awaited.
    }

    @MainActor
    func testRuntimeIdleWaitRetainsOwnerAndCancellationDoesNotCancelTrackedTools() async throws {
        var runtime: MCPToolExecutionRuntime? = MCPToolExecutionRuntime()
        weak let owner = runtime
        let runID = UUID(), executionID = UUID()
        let toolCancelled = OSAllocatedUnfairLock(initialState: false)
        runtime?.registerToolExecution(executionID: executionID, runID: runID, connectionID: nil, toolName: "held") {
            toolCancelled.withLock { $0 = true }
        }
        let entered = expectation(description: "idle wait entered on MainActor")
        let wait = Task { @MainActor [runtime] in
            let runtime = try XCTUnwrap(runtime)
            entered.fulfill()
            try await runtime.awaitNoActiveToolExecutions(runID: runID)
        }
        runtime = nil
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertNotNil(owner)
        XCTAssertTrue(owner?.hasActiveToolExecutions(runID: runID) == true)
        wait.cancel()
        do {
            try await wait.value
            XCTFail("Cancelled waiter must throw")
        } catch is CancellationError {} catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertFalse(toolCancelled.withLock { $0 })
        XCTAssertNil(owner)
    }

    @MainActor
    func testRuntimeIdleWaitResumesOnlyAfterLastTrackedExecution() async throws {
        let runtime = MCPToolExecutionRuntime()
        let runID = UUID(), first = UUID(), second = UUID()
        for id in [first, second] {
            runtime.registerToolExecution(executionID: id, runID: runID, connectionID: nil, toolName: "held", cancel: {})
        }
        let entered = expectation(description: "wait entered")
        var completed = false
        let wait = Task { @MainActor in
            entered.fulfill()
            try await runtime.awaitNoActiveToolExecutions(runID: runID)
            completed = true
        }
        await fulfillment(of: [entered], timeout: 2)
        runtime.unregisterToolExecution(executionID: first)
        XCTAssertFalse(completed)
        XCTAssertTrue(runtime.hasActiveToolExecutions(runID: runID))
        runtime.unregisterToolExecution(executionID: second)
        try await wait.value
        XCTAssertTrue(completed)
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 2)
    }

    @MainActor
    func testRuntimeWaitScopesRemainDistinctFromToolExecutionsAndExpireByCapturedTimeout() {
        let runtime = MCPToolExecutionRuntime()
        let parent = UUID(), child = UUID()
        let metadata = MCPServerViewModel.RequestMetadata(connectionID: nil, clientName: nil, windowID: nil)
        let short = runtime.beginAgentRunWaitScope(parentRunID: parent, metadata: metadata, sessionIDs: [child], timeoutSeconds: 0)
        let long = runtime.beginAgentRunWaitScope(parentRunID: parent, metadata: metadata, sessionIDs: [child], timeoutSeconds: 600)
        XCTAssertTrue(runtime.hasActiveChildAgentRunWaits(runID: parent))
        XCTAssertFalse(runtime.hasActiveToolExecutions(runID: parent))
        runtime.purgeStaleAgentRunWaitScopes(now: Date().addingTimeInterval(61), source: "test")
        XCTAssertEqual(runtime.waitScopeCount(parentRunID: parent), 1)
        let completion = AgentRunWaitScopeCompletion(reason: .cancelled, result: nil, winnerSessionID: nil, pendingSessionIDs: [], errorDescription: nil)
        runtime.endAgentRunWaitScope(short.token, completion: completion)
        XCTAssertTrue(runtime.hasActiveChildAgentRunWaits(runID: parent))
        runtime.endAgentRunWaitScope(long.token, completion: completion)
        XCTAssertFalse(runtime.hasActiveChildAgentRunWaits(runID: parent))
    }

    @MainActor
    func testRuntimeCompletionSurvivesServerDisposalAndRemainsExactlyOnce() async throws {
        var server: MCPServerViewModel? = makeServerViewModel(service: MCPService(
            hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {}
        ))
        weak let presentation = server
        let runtime = try XCTUnwrap(server?.toolExecutionRuntime)
        let runID = UUID(), executionID = UUID()
        runtime.registerToolExecution(executionID: executionID, runID: runID, connectionID: nil, toolName: "held", cancel: {})
        let completion = runtime.makeCompletionHandler(executionID: executionID, toolName: "held")
        server = nil
        XCTAssertNil(presentation, "The retained execution owner must not retain the server presentation")
        XCTAssertTrue(runtime.hasActiveToolExecutions(runID: runID))
        await completion("cancelled")
        await completion("success")
        XCTAssertFalse(runtime.hasActiveToolExecutions(runID: runID))
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 1)
        try await runtime.awaitNoActiveToolExecutions(runID: runID)
    }

    @MainActor
    func testAlreadyCancelledToolIdleWaitDoesNotTakeIdleFastPath() async {
        let server = makeServerViewModel(service: MCPService(
            hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {}
        ))
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await server.awaitNoActiveToolExecutions(runID: UUID())
        }
        do {
            try await task.value
            XCTFail("Already-cancelled idle waiter must throw")
        } catch is CancellationError {
            // The same guard also closes cancellation before continuation installation.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    private func makeServerViewModel(service: MCPService) -> MCPServerViewModel {
        let store = WorkspaceFileContextStore()
        let fileManager = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let aiQueriesService = AIQueriesService(keyManager: keyManager)
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let settingsManager = WindowSettingsManager(windowID: -1)
        let prompt = PromptViewModel(
            fileManager: fileManager,
            aiQueriesService: aiQueriesService,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: settingsManager
        )
        let workspaceManager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let oracle = OracleViewModel(
            aiQueriesService: aiQueriesService,
            promptViewModel: prompt,
            workspaceManager: workspaceManager,
            chatData: ChatDataService()
        )
        return MCPServerViewModel(
            service: service,
            promptVM: prompt,
            oracleVM: oracle,
            workspaceManager: workspaceManager,
            windowID: -1,
            workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("workspace search is not used by these tests")
            },
            ensureGitDataRootLoaded: { _, _ in
                throw MCPError.internalError("git-data loading is not used by these tests")
            }
        )
    }
}

final class MCPHostRoutingOffMainTests: XCTestCase {
    func testToolExecutionRuntimeExecutesBodyAndCleansUpOffMainActor() async throws {
        let runtime = MCPToolExecutionRuntime()
        let runID = UUID()
        let connectionID = UUID()
        let ownerToken = NSObject()
        let ownerID = ObjectIdentifier(ownerToken)
        let context = ToolInvocationContext(
            origin: .trustedLocal,
            invocationID: UUID(),
            requestID: nil,
            toolName: "read_file",
            metadata: MCPRequestMetadata(connectionID: connectionID, clientName: "off-main-test", windowID: 42),
            dispatchAuthorization: nil
        )
        let invocation = MCPAppToolInvocation(toolName: "read_file", windowID: 42, context: context)
        let bodyRanOnMainThread = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let activeCountDuringBody = OSAllocatedUnfairLock<Int?>(initialState: nil)

        let result: String = try await Task.detached(priority: .userInitiated) {
            try await runtime.execute(
                invocation,
                ownerIdentity: ownerID,
                indexedRunID: runID,
                owningRunID: runID,
                validateInvocation: { _, _, _ in true },
                presentation: nil
            ) {
                bodyRanOnMainThread.withLock { $0 = Thread.isMainThread }
                activeCountDuringBody.withLock { $0 = runtime.activeExecutionCount }
                return "ok"
            }
        }.value

        XCTAssertEqual(result, "ok")
        XCTAssertEqual(
            bodyRanOnMainThread.withLock { $0 },
            false,
            "MCPToolExecutionRuntime.execute must run provider bodies off @MainActor"
        )
        XCTAssertEqual(activeCountDuringBody.withLock { $0 }, 1)
        XCTAssertEqual(runtime.activeExecutionCount, 0)
        XCTAssertFalse(runtime.hasActiveToolExecutions(runID: runID))
        XCTAssertEqual(runtime.toolEndedCount(runID: runID), 1)
    }

    #if DEBUG
        func testToolExecutionRuntimeAwaitIdleWaiterWakesAndCancelsOffMainActor() async throws {
            let parked = expectation(description: "both waits are registered")
            parked.expectedFulfillmentCount = 2
            let runtime = MCPToolExecutionRuntime(idleWaiterParkedForTesting: { parked.fulfill() })
            let runID = UUID()
            let executionID = UUID()

            // Register from an off-main thread without touching MainActor.
            await Task.detached(priority: .userInitiated) {
                runtime.registerToolExecution(
                    executionID: executionID,
                    runID: runID,
                    connectionID: nil,
                    toolName: "file_search",
                    cancel: {}
                )
            }.value
            XCTAssertTrue(runtime.hasActiveToolExecutions(runID: runID))

            let cancelled = expectation(description: "cancelled while the tool is still active")
            let drained = expectation(description: "remaining waiter resumed on drain")
            let cancelledWaitTask = Task.detached {
                defer { cancelled.fulfill() }
                try await runtime.awaitNoActiveToolExecutions(runID: runID)
            }
            let waitTask = Task.detached {
                defer { drained.fulfill() }
                try await runtime.awaitNoActiveToolExecutions(runID: runID)
            }
            await fulfillment(of: [parked], timeout: 5)
            cancelledWaitTask.cancel()
            await fulfillment(of: [cancelled], timeout: 5)
            XCTAssertTrue(runtime.containsExecution(executionID))
            runtime.unregisterToolExecution(executionID: executionID)
            await fulfillment(of: [drained], timeout: 5)
            do {
                try await cancelledWaitTask.value
                XCTFail("Expected a parked waiter to be cancellable independently")
            } catch is CancellationError {}
            try await waitTask.value
            XCTAssertEqual(runtime.toolEndedCount(runID: runID), 1)
        }
    #endif

    func testReentrantCancellationClaimsExecutionOnlyOnceAndPreservesSuccessorCount() {
        let runtime = MCPToolExecutionRuntime()
        let run = UUID()
        let connection = UUID()
        let first = UUID()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        runtime.registerToolExecution(
            executionID: first, runID: run, connectionID: connection, toolName: "read_file"
        ) {
            let count = calls.withLock {
                $0 += 1
                return $0
            }
            if count == 1 {
                XCTAssertFalse(runtime.cancelToolExecution(executionID: first, reason: nil))
            }
            runtime.unregisterToolExecution(executionID: first)
        }
        XCTAssertTrue(runtime.cancelToolExecution(executionID: first, reason: nil))
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(runtime.runActivity(runID: run), .init(endedCount: 1, hasActiveTools: false))
        runtime.registerToolExecution(
            executionID: UUID(), runID: run, connectionID: connection, toolName: "read_file"
        ) {
            let successor = UUID()
            runtime.registerToolExecution(
                executionID: successor, runID: run, connectionID: connection, toolName: "file_search", cancel: {}
            )
            runtime.unregisterToolExecution(executionID: successor)
        }
        XCTAssertEqual(runtime.runActivity(runID: run), .init(endedCount: 1, hasActiveTools: true))
        XCTAssertEqual(runtime.cancelActiveToolsForRun(runID: run), 1)
        XCTAssertEqual(runtime.runActivity(runID: run), .init(endedCount: 1, hasActiveTools: false))
        XCTAssertTrue(runtime.executionIDs(connectionID: connection).isEmpty)
    }

    @MainActor
    func testClaudeSteeringRejectsRunReplacedDuringIdleWait() async {
        let original = UUID()
        let successor = UUID()
        let session = AgentTabSession(tabID: UUID())
        session.installRunID(original)
        session.runState = .running
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 42, workspacePathProvider: { _ in nil },
            awaitNoActiveMCPTools: { id in
                XCTAssertEqual(id, original)
                await MainActor.run { session.installRunID(successor) }
            },
            mcpRunActivity: { _ in
                XCTFail("Steering must stop before sampling acknowledgements for the retired run")
                return .init(endedCount: 0, hasActiveTools: false)
            }
        )
        let result = await coordinator.awaitSteeringInterruptSafePoint(
            session: session, runID: original, handler: ClaudeAgentToolTrackingHandler()
        )
        guard case .cancelled = result else { return XCTFail("The old interrupt was admitted") }
        XCTAssertEqual(session.runID, successor)
    }

    @MainActor
    func testCancellationDuringSuspendedAdmissionNeverStartsProvider() async throws {
        let runtime = MCPToolExecutionRuntime()
        let owner = ObjectIdentifier(runtime)
        for step in [2, 3] {
            let connection = UUID()
            let run = UUID()
            let invocation = MCPAppToolInvocation(
                toolName: "read_file", windowID: 42,
                context: .trustedLocal(toolName: "read_file", metadata: .init(connectionID: connection, clientName: "admission-test", windowID: 42))
            )
            let paused = expectation(description: "validation step \(step)")
            let release = AgentSessionLinkStopSignal<Bool>()
            let validationCount = OSAllocatedUnfairLock(initialState: 0)
            let entered = OSAllocatedUnfairLock(initialState: false)
            let work = Task {
                try await runtime.execute(
                    invocation, ownerIdentity: owner, indexedRunID: run,
                    validateInvocation: { _, _, _ in
                        let index = validationCount.withLock {
                            $0 += 1
                            return $0
                        }
                        if index == step {
                            paused.fulfill()
                            return await release.value()
                        }
                        return true
                    }
                ) {
                    entered.withLock { $0 = true }
                }
            }
            await fulfillment(of: [paused], timeout: 5)
            XCTAssertEqual(runtime.executionIDs(connectionID: connection).count, 1)
            if step == 2 {
                work.cancel()
            } else {
                XCTAssertEqual(runtime.cancelActiveToolsForRun(runID: run), 1)
            }
            release.finish(true)
            do {
                try await work.value
                XCTFail("Cancelled admission completed successfully")
            } catch {
                XCTAssertTrue(error is CancellationError || MCPToolExecutionCancelledError.matches(error), "\(error)")
            }
            XCTAssertFalse(entered.withLock { $0 })
            XCTAssertEqual(runtime.activeExecutionCount, 0)
            XCTAssertTrue(runtime.executionIDs(connectionID: connection).isEmpty)
            XCTAssertEqual(runtime.runActivity(runID: run), .init(endedCount: 0, hasActiveTools: false))
        }
    }

    @MainActor
    func testToolAvailabilityStoreLockBackedSnapshotTracksMutationsOffMainActor() async throws {
        let suiteName = "MCPHostRoutingOffMainTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(["agent_self"], forKey: "mcp.disabledTools")
        let shared = ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot()
        let store = ToolAvailabilityStore(defaults: defaults)
        XCTAssertTrue(store.effectiveDisabledToolsSnapshot.contains("self_compact"))
        XCTAssertFalse(store.effectiveDisabledToolsSnapshot.contains("agent_self"))
        XCTAssertEqual(defaults.stringArray(forKey: "mcp.disabledTools"), ["self_compact"])
        let revision = ServerNetworkManager.catalogAdvertisementRevision

        let initialEnabled = await Task.detached(priority: .userInitiated) {
            store.isEnabledSnapshot("read_file")
        }.value
        XCTAssertTrue(initialEnabled)

        await store.toggle("read_file", enabled: false)
        let afterDisable = await Task.detached(priority: .userInitiated) {
            (store.effectiveDisabledToolsSnapshot, store.isEnabledSnapshot("read_file"))
        }.value
        XCTAssertTrue(afterDisable.0.contains("read_file"))
        XCTAssertFalse(afterDisable.1)
        XCTAssertGreaterThan(ServerNetworkManager.catalogAdvertisementRevision, revision)
        XCTAssertEqual(ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot(), shared)

        await store.toggle("read_file", enabled: true)
        let afterEnable = await Task.detached(priority: .userInitiated) {
            (store.effectiveDisabledToolsSnapshot, store.isEnabledSnapshot("read_file"))
        }.value
        XCTAssertFalse(afterEnable.0.contains("read_file"))
        XCTAssertTrue(afterEnable.1)
    }

    #if DEBUG
        @MainActor
        func testWindowStatesManagerRoutingWindowSnapshotTracksOpenWindowsOffMainActor() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("MCPHostRoutingOffMainTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: tempDir.appendingPathComponent("windowSessions.json")
            )

            let emptySnapshot = await Task.detached(priority: .userInitiated) {
                manager.routingSnapshotStore.snapshot
            }.value
            XCTAssertEqual(emptySnapshot, .empty)
            XCTAssertFalse(emptySnapshot.isMultiWindowModeEffectivelyActive)
            XCTAssertFalse(emptySnapshot.hasWindow(id: 1))

            let autoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(autoStart, commit: false) }
            let windowOne = WindowState(automaticProviderModelDiscoveryEnabled: false)
            let windowTwo = WindowState(automaticProviderModelDiscoveryEnabled: false)
            addTeardownBlock { @MainActor in
                for window in [windowOne, windowTwo] {
                    window.beginClose()
                    await window.tearDown()
                }
            }
            await windowOne.workspaceManager.awaitInitialized()
            await windowTwo.workspaceManager.awaitInitialized()
            let shared = WindowRoutingSnapshotStore.sharedSnapshot()
            manager.registerWindowState(windowOne)
            defer { manager.unregisterWindowState(windowOne) }

            let singleSnapshot = await Task.detached(priority: .userInitiated) {
                manager.routingSnapshotStore.snapshot
            }.value
            XCTAssertEqual(singleSnapshot.windowCount, 1)
            XCTAssertFalse(singleSnapshot.isMultiWindowModeEffectivelyActive)
            XCTAssertTrue(singleSnapshot.hasWindow(id: windowOne.windowID))
            XCTAssertFalse(singleSnapshot.hasWindow(id: windowTwo.windowID))

            manager.registerWindowState(windowTwo)

            let multiSnapshot = await Task.detached(priority: .userInitiated) {
                manager.routingSnapshotStore.snapshot
            }.value
            XCTAssertEqual(multiSnapshot.windowCount, 2)
            XCTAssertTrue(multiSnapshot.isMultiWindowModeEffectivelyActive)
            XCTAssertTrue(multiSnapshot.hasWindow(id: windowOne.windowID))
            XCTAssertTrue(multiSnapshot.hasWindow(id: windowTwo.windowID))
            XCTAssertTrue(singleSnapshot.permitsActiveWindowSelection(connectedWindowCount: nil))
            XCTAssertFalse(multiSnapshot.permitsActiveWindowSelection(connectedWindowCount: nil))
            XCTAssertFalse(multiSnapshot.permitsActiveWindowSelection(connectedWindowCount: 2))
            XCTAssertTrue(multiSnapshot.permitsActiveWindowSelection(connectedWindowCount: 1))
            XCTAssertEqual(WindowRoutingSnapshotStore.sharedSnapshot(), shared)
            manager.unregisterWindowState(windowTwo)
            XCTAssertEqual(manager.routingSnapshotStore.snapshot, singleSnapshot)
        }
    #endif

    func testCalculateMCPComponentBreakdownOffMainMatchesSyncAndFastPathsEmpty() async {
        let empty = await MCPTokenBreakdownOffMain.calculate(
            promptText: "",
            instructions: [],
            duplicateUserInstructionsAtTop: true
        )
        XCTAssertEqual(empty.prompt, 0)
        XCTAssertEqual(empty.duplicatePrompt, 0)
        XCTAssertEqual(empty.instructions, 0)

        let prompt = "Explain how MCP host routing avoids MainActor hops."
        let instructions = ["Be concise.", "Cite exact symbol names."]
        let expected = TokenCalculationService.calculateComponentBreakdown(
            promptText: prompt,
            selectedInstructionsText: instructions.joined(separator: "\n\n"),
            fileTreeText: "",
            gitDiffText: nil,
            metadataText: nil,
            duplicateUserInstructionsAtTop: true
        )
        let actual = await MCPTokenBreakdownOffMain.calculate(
            promptText: prompt,
            instructions: instructions,
            duplicateUserInstructionsAtTop: true
        )
        XCTAssertEqual(actual.prompt, expected.prompt)
        XCTAssertEqual(actual.duplicatePrompt, expected.duplicatePrompt)
        XCTAssertEqual(actual.instructions, expected.instructions)
        XCTAssertEqual(actual.fileTree, expected.fileTree)
        XCTAssertEqual(actual.gitDiff, expected.gitDiff)
        XCTAssertEqual(actual.metadata, expected.metadata)
    }
}
