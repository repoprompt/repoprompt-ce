import Darwin
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    @MainActor
    final class ContextBuilderMultiRootDiscoveryDriver {
        let fixture: WorkspaceAuthorityRootTestFixture
        let polling = CodexModelPollingService(client: EmptyModelClient())
        var window: WindowState!
        var constructed = 0
        var streamStarts = 0
        var disposed = 0
        var teardownIDs: [UUID] = []
        /// Actual provider-bound messages keyed by run ID, recorded before the stream body runs.
        var messagesByRunID: [UUID: AgentMessage] = [:]
        private var teardownExpectationsByRunID: [UUID: [XCTestExpectation]] = [:]
        /// Runs observed by the driver (stream entry, per-run join registration, or still active
        /// at shutdown) whose teardown has not completed. Shutdown joins every one cooperatively.
        private(set) var pendingTeardownRunIDs: Set<UUID> = []
        var committed: MCPServerViewModel.ContextBuilderCommittedTabSnapshot?
        var committedByRunID: [UUID: MCPServerViewModel.ContextBuilderCommittedTabSnapshot] = [:]
        var afterCommittedTabSnapshotCaptured: (@MainActor @Sendable (
            UUID,
            MCPServerViewModel.ContextBuilderCommittedTabSnapshot
        ) async -> Void)?
        var providerValidationBody: (() async throws -> Void)?
        var providerValidationError: Error?
        var runSettlementCount = 0
        var providerWorkspacePaths: [String?] = []
        private var teardownWaiters: [CheckedContinuation<Void, Never>] = []
        private var bindingSessionIDs: [UUID] = []
        var connections: [RoutedConnection] = []
        private var parentRuns: [(lease: MCPBootstrapLease, runID: UUID, clientName: String)] = []
        var streamBody: ((UUID) async throws -> Void)?
        let teardown = XCTestExpectation(description: "real run teardown joined")
        private var previousWindows: [WindowState] = []
        private var networkWasRunning = false

        var vm: ContextBuilderAgentViewModel {
            window.contextBuilderAgentViewModel
        }

        var manager: WorkspaceManagerViewModel {
            window.workspaceManager
        }

        var files: WorkspaceFilesViewModel {
            window.workspaceFilesViewModel
        }

        var tabID: UUID {
            fixture.workspace.activeComposeTabID!
        }

        init(fixture: WorkspaceAuthorityRootTestFixture) {
            self.fixture = fixture
        }

        static func withDriver(
            rootNames: [String] = ["A", "B"], routedRuntime: Bool = false, readmeContent: String = "fixture",
            configuration: @escaping ([String]) -> [String] = { Array($0.prefix(2)) },
            _ body: @escaping (ContextBuilderMultiRootDiscoveryDriver) async throws -> Void
        ) async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture(
                rootNames: rootNames, configuration: configuration, readmeContent: readmeContent
            ) { fixture in
                let driver = ContextBuilderMultiRootDiscoveryDriver(fixture: fixture)
                let operation = {
                    do {
                        try await fixture.perform("discovery window setup") { try await driver.setUp() }
                        try await body(driver)
                        await driver.shutdown()
                    } catch {
                        await driver.shutdown()
                        throw error
                    }
                }
                if routedRuntime {
                    let globals = AppGlobalMCPServiceComposition.shared
                    let initialRegistration = globals.registrationScopeStateForTesting
                    let initialRuntimeID = AppDomainRuntimeComposition.shared.runtime.identity.runtimeID
                    defer {
                        XCTAssertEqual(globals.registrationScopeStateForTesting, initialRegistration)
                        XCTAssertEqual(AppDomainRuntimeComposition.shared.runtime.identity.runtimeID, initialRuntimeID)
                        XCTAssertNil(AppDomainRuntimeComposition.shared.runtimeForTesting)
                    }
                    try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime, operation: operation)
                    XCTAssertNil(AppDomainRuntimeComposition.shared.runtimeForTesting)
                } else {
                    try await operation()
                }
            }
        }

        private func setUp() async throws {
            previousWindows = WindowStatesManager.shared.allWindows
            networkWasRunning = await ServerNetworkManager.shared.isRunning()
            window = WindowState(
                contextBuilderProviderFactory: { [unowned self] _, _, path, _ in
                    constructed += 1
                    providerWorkspacePaths.append(path)
                    return Provider(driver: self)
                }, domainRuntime: fixture.runtime,
                keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
                codexModelPollingService: polling,
                loadStoredAPISettingsDataOnInit: false
            )
            WindowStatesManager.shared.registerWindowState(window)
            await window.awaitWorkspaceRoutingReadiness(for: fixture.workspace.id)
            let workspace = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
            _ = await manager.switchWorkspace(to: workspace, saveState: false, reason: "isolated discovery fixture")
            XCTAssertEqual(manager.activeWorkspaceID, workspace.id)
            let ticket = try XCTUnwrap(manager.requestRootReconciliation(workspaceID: workspace.id))
            _ = try await manager.awaitRootReconciliationCompletion(ticket: ticket)
            vm.installRunTestHooks(.init(
                beforeProcessingProviderEvent: nil, providerEventDisposition: nil,
                teardownCompleted: { [weak self] runID in
                    guard let self else { return }
                    teardownIDs.append(runID)
                    pendingTeardownRunIDs.remove(runID)
                    teardown.fulfill()
                    teardownExpectationsByRunID.removeValue(forKey: runID)?.forEach { $0.fulfill() }
                    let waiters = teardownWaiters
                    teardownWaiters.removeAll()
                    waiters.forEach { $0.resume() }
                },
                validateContextBuilderProviders: { [weak self] in
                    do { try await self?.providerValidationBody?() }
                    catch { self?.providerValidationError = error }
                    self?.window.apiSettingsViewModel.isClaudeCodeConnected = true
                    self?.window.apiSettingsViewModel.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
                },
                committedTabSnapshotCaptured: { [weak self] runID, snapshot in
                    self?.committed = snapshot
                    self?.committedByRunID[runID] = snapshot
                },
                afterCommittedTabSnapshotCaptured: { [weak self] runID, snapshot in
                    await self?.afterCommittedTabSnapshotCaptured?(runID, snapshot)
                }
            ))
        }

        /// A window can detach its shell while an Agent retains the root. Replacement cases
        /// must revoke the existing lifetime before they can install another at the same path.
        func removePrimaryRootForReplacement(at path: String) async throws {
            let primary = await files.workspaceFileContextStore.exactRootRef(path: path, kind: .primaryWorkspace)
            let outcome = try await files.unloadRootFolder(XCTUnwrap(primary), kind: .primaryWorkspace)
            XCTAssertEqual(outcome, .unloaded)
        }

        func resolve(
            tabID: UUID? = nil,
            bindings: [AgentSessionWorktreeBinding] = [],
            diagnosticSink: ContextBuilderWorkspaceReadinessDiagnosticSink? = nil,
            boundWorkspaceProbe: ContextBuilderBoundWorkspaceProbe = .init()
        ) async throws -> ContextBuilderWorkspaceContext {
            let resolvedTabID = tabID ?? self.tabID
            let snapshot = MCPServerViewModel.TabContextSnapshot(
                tabID: resolvedTabID, windowID: window.windowID, workspaceID: fixture.workspace.id,
                promptText: "SENSITIVE_DISCOVERY_PROMPT", selection: StoredSelection(), selectedMetaPromptIDs: [],
                tabName: "Fixture", runID: UUID(), activeAgentSessionID: UUID(),
                worktreeBindingState: .hydrated(bindings), explicitlyBound: true
            )
            if !bindings.isEmpty { bindingSessionIDs.append(snapshot.activeAgentSessionID!) }
            return try await ContextBuilderWorkspaceContext.resolve(
                from: snapshot, workspaceRepoPaths: fixture.workspace.repoPaths,
                workspaceDirectoryPath: fixture.workspaceURL.deletingLastPathComponent().path,
                workspaceManager: manager, readinessDiagnosticSink: diagnosticSink, boundWorkspaceProbe: boundWorkspaceProbe
            )
        }

        func authority(_ context: ContextBuilderWorkspaceContext) async throws -> ContextBuilderResolvedRunAuthority {
            let authority = try await vm.resolveMCPRunAuthority(
                identity: .init(workspaceID: fixture.workspace.id, tabID: context.tabID),
                nestedTabContext: context.nestedDiscoveryTabContext(runID: context.frozenTabContext.runID!),
                workspaceContext: context, responseType: nil, oraclePreset: nil
            )
            if let providerValidationError { throw providerValidationError }
            return authority
        }

        func run(
            _ context: ContextBuilderWorkspaceContext,
            authority: ContextBuilderResolvedRunAuthority,
            progress: ContextBuilderMCPProgressReporter? = nil
        ) async throws -> ContextBuilderAgentViewModel.MCPContextBuilderRunCompletion {
            let token = try vm.beginMCPControlledRun(
                forTabID: context.tabID, workspaceID: fixture.workspace.id, responseType: nil, planModelName: nil
            )
            defer {
                runSettlementCount += 1
                vm.clearMCPControlledRun(forTabID: context.tabID, controlToken: token)
            }
            return try await vm.runContextBuilderForMCP(
                authority: authority, workspaceContext: context, mcpControlToken: token, progressReporter: progress
            )
        }

        func connectInvokingAgent(_ context: ContextBuilderWorkspaceContext) async throws -> RoutedConnection {
            await window.mcpServer.startServer()
            XCTAssertTrue(window.mcpServer.windowToolsEnabled)
            let runID = try XCTUnwrap(context.frozenTabContext.runID)
            let agent = AgentProviderKind.codexExec
            let name = try XCTUnwrap(agent.mcpClientNameHint)
            // A queued frozen invoking context owns session identity. A tabID policy would
            // intentionally recapture the ordinary compose tab, which has no Agent Mode session.
            let lease = MCPBootstrapLease(spec: .headless(
                runID: runID, gateID: UUID(), clientName: name, windowID: window.windowID,
                restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                additionalTools: AgentModeMCPPolicyInstaller.additionalTools(for: agent),
                reason: "isolated invoking Agent Mode run", ttl: 30, purpose: .agentModeRun,
                requiresExpectedAgentPID: agent.requiresExpectedPIDOwnedAgentModeMCPRouting
            ))
            // These in-process parents share the XCTest PID, unlike distinct provider processes.
            // Once routed, their connection/run bindings are authoritative; keeping the old
            // bootstrap PID would make the next parent correctly fail as ambiguous_run_policy.
            for prior in parentRuns where connections.contains(where: {
                window.mcpServer.connectionBindingSnapshot(route: window.mcpServer.routeResources, forConnection: $0.connectionID).runID == prior.runID
            }) {
                await ServerNetworkManager.shared.clearExpectedAgentPID(getpid(), for: prior.clientName, runID: prior.runID)
            }
            parentRuns.append((lease, runID, name))
            let acquired = await lease.acquire()
            XCTAssertTrue(acquired)
            window.mcpServer.installFrozenTabContext(route: window.mcpServer.routeResources, clientID: nil, clientName: name, context: context.frozenTabContext)
            await ServerNetworkManager.shared.registerExpectedAgentPID(getpid(), for: name, runID: runID)
            let connection = try await connect(name: name, purpose: .agentModeRun)
            let routed = await lease.releaseWhenRouted(timeoutMs: 5000)
            XCTAssertTrue(routed)
            XCTAssertEqual(window.mcpServer.connectionBindingSnapshot(route: window.mcpServer.routeResources, forConnection: connection.connectionID).runID, runID)
            XCTAssertEqual(try promotedSnapshot(for: connection).activeAgentSessionID, context.frozenTabContext.activeAgentSessionID)
            return connection
        }

        func invoke(using connection: RoutedConnection, responseType: String = "clarify") async throws -> (content: [MCP.Tool.Content], isError: Bool?) {
            defer { runSettlementCount += 1 }
            return try await connection.client.callTool(name: "context_builder", arguments: [
                "instructions": .string("SENSITIVE_DISCOVERY_PROMPT"), "response_type": .string(responseType), "_rawJSON": .bool(true)
            ])
        }

        func connectChild(runID: UUID) async throws -> RoutedConnection {
            let network = ServerNetworkManager.shared
            let name = AgentProviderKind.claudeCode.mcpClientNameHint!
            let policies = await network.debugPendingPolicySnapshot(for: name)
            XCTAssertEqual(policies.count(where: { $0.runID == runID && $0.purpose == .discoverRun }), 1)
            _ = try activeTabID(forRunID: runID)
            // The injected provider has no process launcher. Supply the same
            // registration as the real discovery child, including its v3 ticket.
            let current = await network.runPolicyStateByRunID[runID]?.cleanupReceipt
            let registration = try XCTUnwrap(current)
            XCTAssertTrue(registration.routeOwner === window.mcpServer.routeResources)
            let ticket = try XCTUnwrap(registration.runBindingTicket)
            await network.registerExpectedAgentPID(getpid(), for: name, runID: runID, registration: registration)
            let child = try await connect(name: name, purpose: .discoverRun, ticket: ticket)
            let owner = window.mcpServer.runRouteBindings.cleanupOwnership(for: child.connectionID)
            XCTAssertEqual(owner?.policyID, registration.policyID)
            let bound = await network.ownedRunRoutingRegistration(for: child.connectionID)
            XCTAssertTrue(bound == registration, "Only the pending discovery registration may own the child")
            return child
        }

        func installAdditionalTab(name: String = "Concurrent") async throws -> UUID {
            let createdTab = await window.promptManager.createBackgroundComposeTab(
                strategy: .blank,
                name: name
            )
            let tab = try XCTUnwrap(createdTab)
            // Tab creation saves through the window manager, not the fixture's manager.
            await manager.debugDrainScheduledSaves()
            try await fixture.settle()
            XCTAssertNotNil(manager.workspace(withID: fixture.workspace.id)?.composeTabs.first(where: { $0.id == tab.id }))
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: canonical.document.documentBytes,
                fileURL: canonical.document.fileURL
            )
            XCTAssertNotNil(canonicalWorkspace.composeTabs.first(where: { $0.id == tab.id }))
            return tab.id
        }

        /// Per-run teardown join for journeys that admit more than one run. Every call returns a
        /// fresh expectation (an XCTestExpectation must not be waited on twice); already torn-down
        /// runs return one that is fulfilled immediately.
        func teardownExpectation(runID: UUID) -> XCTestExpectation {
            let expectation = XCTestExpectation(description: "run teardown joined for \(runID)")
            if teardownIDs.contains(runID) {
                expectation.fulfill()
            } else {
                notePendingTeardown(runID: runID)
                teardownExpectationsByRunID[runID, default: []].append(expectation)
            }
            return expectation
        }

        private func notePendingTeardown(runID: UUID) {
            guard !teardownIDs.contains(runID) else { return }
            pendingTeardownRunIDs.insert(runID)
        }

        func activeTabID(forRunID runID: UUID) throws -> UUID {
            try XCTUnwrap(
                manager.activeWorkspace?.composeTabs
                    .map(\.id)
                    .first(where: { vm.activeRunIDForTesting(tabID: $0) == runID })
            )
        }

        func storedPrompt(tabID: UUID) -> String? {
            manager.workspace(withID: fixture.workspace.id)?.composeTabs
                .first(where: { $0.id == tabID })?
                .promptText
        }

        func connect(name: String, purpose: MCPRunPurpose, ticket: String? = nil) async throws -> RoutedConnection {
            let connection = try await Self.openConnection(name: name, purpose: purpose, ticket: ticket)
            connections.append(connection)
            return connection
        }

        static func openConnection(name: String, purpose: MCPRunPurpose, ticket: String? = nil) async throws -> RoutedConnection {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            defer { for fd in descriptors where fd >= 0 {
                Darwin.close(fd)
            } }
            var peerPID: pid_t = 0
            var peerSize = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(descriptors[0], SOL_LOCAL, LOCAL_PEERPID, &peerPID, &peerSize) == 0, peerPID > 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            }
            XCTAssertEqual(peerPID, getpid())
            let id = UUID()
            let token = "discovery-fixture-" + UUID().uuidString
            let network = ServerNetworkManager.shared
            let server = try BootstrapSocketConnectionManager(
                connectionID: id, sessionToken: token, clientPid: Int(getpid()), observedKernelPeerPID: Int(peerPID),
                clientName: name, purpose: purpose, codeMapsDisabled: true, connectedFD: descriptors[0], parentManager: network
            )
            descriptors[0] = -1
            let transport = try UnixSocketMCPTransport(connectedFD: descriptors[1], connectionID: id, correlationConnectionID: token)
            descriptors[1] = -1
            await network.debugInstallDirectAdmissionConnectionForTesting(connectionID: id, connection: server, pendingClientID: name)
            if let ticket {
                await network.debugSetBootstrapRunBindingTicketForTesting(ticket, connectionID: id)
            }
            _ = await network.debugInstallConnectionLimiterForTesting(connectionID: id)
            let connection = RoutedConnection(client: Client(name: name, version: "1.0"), connectionID: id, server: server)
            do {
                try await server.start { info in
                    guard info.name == name else { return false }
                    // Match ServerController's real pre-approval capacity admission. Only the
                    // user approval answer is substituted; admission/index ownership is not.
                    guard await network.tryReserveConnectionSlot(connectionID: id, clientID: info.name) else { return false }
                    return await network.debugCompleteApprovedAgentInitialization(
                        clientName: name, connectionID: id, sessionToken: token, clientPid: Int(getpid())
                    )
                }
                _ = try await connection.client.connect(transport: transport)
                return connection
            } catch {
                await transport.disconnect()
                await connection.cleanup()
                throw error
            }
        }

        func promotedSnapshot(for connection: RoutedConnection) throws -> MCPServerViewModel.TabContextSnapshot {
            try window.mcpServer.resolveTabContextSnapshot(
                route: window.mcpServer.routeResources,
                from: .init(connectionID: connection.connectionID, clientName: nil, windowID: window.windowID),
                toolName: "read_file",
                startMirroring: false
            ).snapshot
        }

        func discover(using connection: RoutedConnection, loadUnrelatedRoot: Bool = true) async throws {
            for path in fixture.rootPaths.prefix(2) {
                let reply = try await connection.client.callTool(name: "read_file", arguments: ["path": .string(path + "/README.md")])
                XCTAssertNotEqual(reply.isError, true, Self.text(reply))
                XCTAssertTrue(Self.text(reply).contains("fixture"))
            }
            if loadUnrelatedRoot {
                // The unrelated directory is genuinely loaded. Changing the visible root set
                // after the allowed reads must revoke the nested run's frozen file scope.
                XCTAssertNotNil(
                    try promotedSnapshot(for: connection).frozenLookupContext,
                    "Nested lookup scope was lost before the unrelated root loaded"
                )
                try await files.loadFolder(at: URL(fileURLWithPath: fixture.rootPaths[2]), for: fixture.workspace)
                let loadedRoots = await files.workspaceFileContextStore.roots()
                XCTAssertTrue(loadedRoots.contains { $0.standardizedFullPath == fixture.rootPaths[2] })
                do {
                    let reply = try await connection.client.callTool(name: "read_file", arguments: [
                        "path": .string(fixture.rootPaths[2] + "/README.md"), "_rawJSON": .bool(true)
                    ])
                    let value = try XCTUnwrap(Self.text(reply).data(using: .utf8))
                    let result = try JSONDecoder().decode(ToolResultDTOs.ReadFileReply.self, from: value)
                    XCTAssertEqual(result.errorCode, "workspace_authority_superseded", "Unrelated root was readable")
                } catch is MCPError { /* Actual dispatcher may reject as a JSON-RPC error. */ }
                XCTAssertNil(
                    try promotedSnapshot(for: connection).frozenLookupContext,
                    "Changed root catalog must revoke nested lookup scope"
                )
                // Restore the configured primary manifest before its commit validation.
                await files.unloadRootFolderPath(fixture.rootPaths[2])
            }
            let selected = try await connection.client.callTool(name: "manage_selection", arguments: [
                "op": .string("set"), "paths": .array(fixture.rootPaths.prefix(2).map { .string($0 + "/README.md") }), "mode": .string("full")
            ])
            XCTAssertNotEqual(selected.isError, true, Self.text(selected))
            let prompt = try await connection.client.callTool(name: "prompt", arguments: ["op": .string("set"), "text": .string("ROUTED_DISCOVERY_RESULT")])
            XCTAssertNotEqual(prompt.isError, true, Self.text(prompt))
        }

        static func text(_ result: (content: [MCP.Tool.Content], isError: Bool?)) -> String {
            result.content.compactMap { if case let .text(text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        }

        final class RoutedConnection {
            let client: Client
            let connectionID: UUID
            let server: BootstrapSocketConnectionManager
            var cleanupCount = 0
            init(client: Client, connectionID: UUID, server: BootstrapSocketConnectionManager) {
                self.client = client
                self.connectionID = connectionID
                self.server = server
            }

            func cleanup() async {
                guard cleanupCount == 0 else { return }
                cleanupCount += 1
                await client.disconnect()
                await server.stop()
                let network = ServerNetworkManager.shared
                await network.debugRemoveConnection(connectionID)
                let state = await network.debugDirectAdmissionStateForTesting(connectionID: connectionID)
                XCTAssertNil(state.pendingClientID)
                XCTAssertNil(state.indexedClientID)
                XCTAssertTrue(state.activeClientIDs.isEmpty)
                XCTAssertFalse(state.hasStats)
                XCTAssertNil(state.connectionLifecycleGeneration)
                let history = await network.debugConnectionHistoryPayload(
                    limit: 200, clientName: nil, sessionFingerprint: nil, connectionID: connectionID
                )
                let events = history["events"] as? [[String: Any]] ?? []
                XCTAssertEqual(events.count(where: { $0["event"] as? String == "removed" }), 1)
            }
        }

        func assertReleased(runID: UUID) async throws {
            try await fixture.awaitGateEvent(teardown)
            XCTAssertEqual(teardownIDs, [runID])
            XCTAssertEqual(runSettlementCount, 1)
            XCTAssertNil(vm.activeRunIDForTesting(tabID: tabID))
            XCTAssertFalse(vm.isRunTeardownPendingForTesting(runID: runID))
            let token = try vm.beginMCPControlledRun(forTabID: tabID, responseType: nil, planModelName: nil)
            vm.clearMCPControlledRun(forTabID: tabID, controlToken: token)
            let pending = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: AgentProviderKind.claudeCode.mcpClientNameHint!)
            XCTAssertFalse(pending.contains { $0.runID == runID })
            let routingWaiters = await MCPRoutingWaiter.debugContinuationCount(runID: runID)
            XCTAssertEqual(routingWaiters, 0)
            let activeGate = await HeadlessAgentConnectionGate.shared.debugActiveConnectionID()
            XCTAssertNotEqual(activeGate, runID)
        }

        func assertRoutedLeaseReleasedExactlyOnce(runID: UUID) async throws {
            let payload = await ServerNetworkManager.shared.debugRunRoutingHistoryPayload(runID: runID, limit: 200)
            let events = try XCTUnwrap(payload["events"] as? [[String: Any]])
            let releases = events.filter { $0["event"] as? String == "lease_gate_release" }
            XCTAssertEqual(releases.count, 1)
            XCTAssertEqual((releases.first?["fields"] as? [String: String])?["released"], "true")
            let routes = events.filter { $0["event"] as? String == "route_wait_completed" }
            XCTAssertEqual(routes.count, 1)
            XCTAssertEqual((routes.first?["fields"] as? [String: String])?["outcome"], "routed")
        }

        func assertLeaseFailedExactlyOnce(runID: UUID) async throws {
            let payload = await ServerNetworkManager.shared.debugRunRoutingHistoryPayload(runID: runID, limit: 200)
            let events = try XCTUnwrap(payload["events"] as? [[String: Any]])
            XCTAssertEqual(events.count(where: { $0["event"] as? String == "lease_cancelled" }), 1)
            let cleanup = events.filter { $0["event"] as? String == "lease_cleanup_completed" }
            XCTAssertEqual(cleanup.count, 1)
            let fields = try XCTUnwrap(cleanup.first?["fields"] as? [String: String])
            XCTAssertEqual(fields["owns_gate"], "false")
            XCTAssertEqual(fields["gate_released"], "true")
            XCTAssertEqual(fields["routing_cleaned"], "true")
            XCTAssertEqual(fields["policy_cleared"], "true")
        }

        private func shutdown() async {
            // Detach the one-shot post-root-capture hook before opening gates or joining owned
            // work, so no late file request can enter it. `window` is absent on setup failure.
            if let window {
                window.workspaceManager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting(nil)
            }
            fixture.releaseAllGates()
            if let window {
                if let active = vm.activeRunIDForTesting(tabID: tabID) { notePendingTeardown(runID: active) }
                let needsTeardownJoin = vm.activeRunIDForTesting(tabID: tabID) != nil || constructed > 0
                manager.rootReconciliationGateForTesting = nil
                manager.rootReconciliationWaiterCountDidChangeForTesting = nil
                manager.rootProbeFailureForTesting = nil
                await vm.cancelAllActiveRuns()
                await fixture.joinOwnedTasks()
                providerValidationBody = nil
                providerValidationError = nil
                afterCommittedTabSnapshotCaptured = nil
                streamBody = nil
                if needsTeardownJoin, teardownIDs.isEmpty {
                    await withCheckedContinuation { teardownWaiters.append($0) }
                }
                // Runs admitted after an earlier teardown are joined too. This is the same
                // cooperative join as above: it waits for the run's own teardown and has no deadline.
                while !pendingTeardownRunIDs.isEmpty {
                    await withCheckedContinuation { teardownWaiters.append($0) }
                }
                for parent in parentRuns {
                    await parent.lease.cancelAndCleanup()
                    window.mcpServer.removeTabContext(route: window.mcpServer.routeResources, forConnectionID: nil, clientName: parent.clientName, windowID: window.windowID, runID: parent.runID)
                }
                for connection in connections {
                    await connection.cleanup()
                }
                vm.clearStartupObservationForTesting()
                for sessionID in bindingSessionIDs {
                    await WorkspaceRootBindingProjectionMaterializer(store: files.workspaceFileContextStore).release(sessionID: sessionID)
                }
                await window.joinDomainWorkspaceBridgeForTesting()
                await window.tearDown()
                await manager.debugDrainScheduledSaves()
                for workspace in manager.workspaces {
                    await manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                }
                for root in await files.workspaceFileContextStore.roots() {
                    await files.unloadRootFolderPath(root.standardizedFullPath)
                }
                vm.installRunTestHooks(nil)
                WindowStatesManager.shared.allWindows = previousWindows
            }
            await polling.shutdown()
            if !networkWasRunning { await ServerNetworkManager.shared.stop() }
        }

        @MainActor
        private final class Provider: HeadlessAgentProvider {
            unowned let driver: ContextBuilderMultiRootDiscoveryDriver
            init(driver: ContextBuilderMultiRootDiscoveryDriver) {
                self.driver = driver
            }

            func streamAgentMessage(_ message: AgentMessage, runID: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
                driver.streamStarts += 1
                let id = try XCTUnwrap(runID)
                driver.messagesByRunID[id] = message
                driver.notePendingTeardown(runID: id)
                if let body = driver.streamBody { try await body(id) }
                else { throw NSError(domain: "Fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "unexpected stream start"]) }
                return AsyncThrowingStream { $0.finish() }
            }

            func dispose() async {
                driver.disposed += 1
            }
        }

        private actor EmptyModelClient: CodexModelListingClient {
            func listModels(limit: Int) async throws -> [CodexAppServerClient.RemoteModel] {
                []
            }

            func stop() async {}
        }
    }

    @MainActor
    final class RoutedDiscoveryProvider: HeadlessAgentProvider {
        typealias Connection = ContextBuilderMultiRootDiscoveryDriver.RoutedConnection
        let registration: MCPRunRoutingCleanupReceipt
        let name: String
        let explore: (Connection) async throws -> Void
        let disposalGate: TestReleaseFence?
        var connection: Connection?
        var retry: (@MainActor () async throws -> MCPRunRoutingCleanupReceipt)?
        var assistantOutput: String?
        var finalRegistration: MCPRunRoutingCleanupReceipt?
        private(set) var message: AgentMessage?

        init(registration: MCPRunRoutingCleanupReceipt, name: String, disposalGate: TestReleaseFence? = nil, explore: @escaping (Connection) async throws -> Void) {
            self.registration = registration
            self.name = name
            self.disposalGate = disposalGate
            self.explore = explore
        }

        func streamAgentMessage(_ message: AgentMessage, runID: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
            self.message = message
            XCTAssertEqual(registration.runID, runID)
            await ServerNetworkManager.shared.registerExpectedAgentPID(getpid(), for: name, runID: runID, registration: registration)
            var child = try await ContextBuilderMultiRootDiscoveryDriver.openConnection(name: name, purpose: .discoverRun)
            connection = child
            if let retry {
                let edit = try await child.client.callTool(name: "prompt", arguments: ["op": .string("set"), "text": .string("Draft before retry")])
                XCTAssertNotEqual(edit.isError, true)
                let firstID = child.connectionID
                await child.cleanup()
                XCTAssertEqual((registration.routeOwner?.contextBuilderRuns[registration.runID] as? HostContextBuilderRun)?.detachedConnectionID, firstID)
                let next = try await retry()
                XCTAssertNotEqual(registration.policyID, next.policyID)
                await ServerNetworkManager.shared.registerExpectedAgentPID(getpid(), for: name, runID: runID, registration: next)
                child = try await ContextBuilderMultiRootDiscoveryDriver.openConnection(name: name, purpose: .discoverRun)
                connection = child
                finalRegistration = next
                await ServerNetworkManager.shared.clearExpectedAgentPID(getpid(), for: name, runID: runID, registration: registration)
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: registration)
                let read = try await child.client.callTool(name: "prompt", arguments: ["op": .string("get")])
                XCTAssertTrue(ContextBuilderMultiRootDiscoveryDriver.text(read).contains("Draft before retry"))
            }
            try await explore(child)
            return AsyncThrowingStream { continuation in
                if let assistantOutput { continuation.yield(.init(type: "final_content", text: assistantOutput, reasoning: nil, promptTokens: nil, completionTokens: nil, cost: nil)) }
                continuation.finish()
            }
        }

        func dispose() async {
            await connection?.cleanup()
            await disposalGate?.enterAndWait()
            await ServerNetworkManager.shared.clearExpectedAgentPID(getpid(), for: name, runID: registration.runID, registration: finalRegistration ?? registration)
        }
    }

    /// An upstream discovery process that has started but has not connected its MCP client yet.
    /// Disposal releases the stream even when route cancellation races its first event.
    @MainActor
    final class ParkedHostDiscovery: HeadlessAgentProvider {
        private(set) var started = false
        private(set) var disposed = false
        private var stream: AsyncThrowingStream<AIStreamResult, Error>.Continuation?

        func streamAgentMessage(_: AgentMessage, runID _: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
            let (events, continuation) = AsyncThrowingStream<AIStreamResult, Error>.makeStream()
            stream = continuation
            started = true
            return events
        }

        func dispose() async {
            disposed = true
            stream?.finish(throwing: CancellationError())
        }
    }

    extension AgentSavedSessionRuntimeLoadingTests {
        func verifyIndependentContextBuilder(
            host: AgentSessionRuntimeHost,
            settings: APISettingsViewModel,
            workspace: WorkspaceModel,
            witness: URL,
            transport: ControlledHostOracleTransport, parent: PersistentMCPTestEndpoint,
            invoke: @escaping @MainActor (String, [String: Value]) async throws -> Value
        ) async throws -> String {
            let global = GlobalSettingsStore.shared
            let prior = global.globalAgentModelsProfile()
            let originalBehavior = global.contextBuilderBehaviorSettings()
            var behavior = originalBehavior
            let wasClaudeConnected = settings.isClaudeCodeConnected
            let exposed = global.mcpShowModelPresets()
            let disabled = global.mcpTemporarilyDisablePresets()
            settings.isClaudeCodeConnected = true
            settings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode, .openCode])
            var config = prior
            config.contextBuilderAgentRaw = AgentProviderKind.claudeCode.rawValue
            config.planningModelRaw = nil
            global.setGlobalAgentModelsProfile(config, contextBuilderWriteIntent: .userInitiated)
            global.setMCPShowModelPresets(false, commit: false)
            global.setMCPTemporarilyDisablePresets(true, commit: false)
            defer {
                global.setContextBuilderBehaviorSettings(originalBehavior, commit: false)
                global.setGlobalAgentModelsProfile(prior, contextBuilderWriteIntent: .userInitiated)
                global.setMCPShowModelPresets(exposed, commit: false)
                global.setMCPTemporarilyDisablePresets(disabled, commit: false)
                settings.isClaudeCodeConnected = wasClaudeConnected
                host.discoveryProviderForTesting = nil
            }
            let disposalGate = TestReleaseFence()
            defer { disposalGate.release() }
            var drainingChild: RoutedDiscoveryProvider.Connection?
            var question: Task<String, Error>?
            var launches = 0
            var checkNestedSurface = true
            var testedEnabledQuestion = false
            var parkProvider = false
            var parked = false
            let initialPrompt = "<taskname='  Saved   discovery  '/>\nUse the scoped saved context"
            let promptOverride = "Stale override"
            var expectedOverride: String? = promptOverride
            var publishPatch = false
            var stagedFileTokens: Int?
            let activation = try XCTUnwrap(host.workspaceActivation)
            let command = try XCTUnwrap(host.scope.sessions.values.first.flatMap { try? host.scope.admit(session: $0, expectedWorkspaceID: workspace.id) })
            func carrier() async throws -> ComposeTabState {
                let snapshot = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
                return try XCTUnwrap(activation.executionTab(in: XCTUnwrap(snapshot), command: command))
            }
            let initialCarrier = try await carrier()
            let initialTitle = activation.savedTitle
            XCTAssertEqual(initialCarrier.name, "Saved target")
            let savedDiscoveryInstructions = initialCarrier.contextBuilder.instructions
            XCTAssertTrue(savedDiscoveryInstructions.contains("code review"))
            let explicitDiscoveryInstructions = "Inspect Witness.swift"
            var prompt = initialPrompt
            var currentProvider: RoutedDiscoveryProvider?
            host.discoveryProviderForTesting = { authority, registration, replacement in
                launches += 1
                let provider = RoutedDiscoveryProvider(registration: registration, name: authority.agentKind.mcpClientNameHint!, disposalGate: authority.configuration.runBehavior.allowClarifyingQuestions ? disposalGate : nil) { child in
                    @MainActor func call(_ name: String, _ args: [String: Value] = [:]) async throws -> String {
                        let value = try await child.client.callTool(name: name, arguments: args)
                        let output = ContextBuilderMultiRootDiscoveryDriver.text(value)
                        guard value.isError != true else { throw MCPError.invalidRequest("\(name): \(output)") }
                        return output
                    }
                    @MainActor func checkParent() async throws {
                        let data = try await parent.client.request(method: "tools/list", params: [:])
                        let object = try MCPExportWatchdogIntegrationTests.responseObject(from: data)
                        let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                        let names = Set(tools.compactMap { $0["name"] as? String })
                        XCTAssertTrue(names.contains("context_builder"))
                        XCTAssertTrue(names.isDisjoint(with: ["prompt", "workspace_context"]))
                    }
                    if launches == 1 { try await checkParent() }
                    let tools = try await child.client.listTools().tools
                    let promptTool = try XCTUnwrap(tools.first { $0.name == "prompt" })
                    let snapshotTool = try XCTUnwrap(tools.first { $0.name == "workspace_context" })
                    let promptFields = try XCTUnwrap(promptTool.inputSchema.objectValue?["properties"]?.objectValue)
                    XCTAssertEqual(Set(promptFields.keys), ["op", "text"])
                    XCTAssertEqual(Set(promptFields["op"]?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? []), ["get", "set", "append", "clear"])
                    let snapshotFields = try XCTUnwrap(snapshotTool.inputSchema.objectValue?["properties"]?.objectValue)
                    XCTAssertEqual(Set(snapshotFields.keys), ["op", "include", "path_display"])
                    XCTAssertEqual(snapshotFields["op"]?.objectValue?["enum"], .array([.string("snapshot")]))
                    XCTAssertFalse(snapshotTool.inputSchema.objectValue?["required"]?.arrayValue?.contains(.string("op")) ?? false)
                    XCTAssertEqual(tools.contains { $0.name == "ask_user" }, authority.configuration.runBehavior.allowClarifyingQuestions)
                    try await checkParent()
                    _ = try await call(snapshotTool.name)
                    @MainActor func json(_ name: String, _ args: [String: Value]) async throws -> Value {
                        var args = args
                        args["_rawJSON"] = .bool(true)
                        let raw = try await call(name, args)
                        return try JSONDecoder().decode(Value.self, from: Data(raw.utf8))
                    }
                    if checkNestedSurface {
                        // Rebind the same child connection and run to a different writer incarnation.
                        // Neither its previously captured handle nor a new socket call may retain discovery access.
                        let route = host.route
                        let metadata = MCPRequestMetadata(connectionID: child.connectionID, clientName: nil, windowID: host.routeID)
                        let captured = try route.fileReadConnection(metadata: metadata)
                        let original = try XCTUnwrap(route.runRouteBindings.tabContextByConnectionID[child.connectionID])
                        let writer = try XCTUnwrap(captured.writerAtBinding)
                        var rebound = original
                        rebound.modelWriterAtBinding = .captured(.init(scopeID: writer.scopeID, incarnationID: UUID(), workspaceID: writer.workspaceID, restoration: writer.restoration))
                        do {
                            route.runRouteBindings.tabContextByConnectionID[child.connectionID] = rebound
                            defer { route.runRouteBindings.tabContextByConnectionID[child.connectionID] = original }
                            XCTAssertNil(route.discoveryRun(captured))
                            let reboundTools = try await child.client.listTools().tools
                            XCTAssertFalse(reboundTools.contains { $0.name == promptTool.name || $0.name == snapshotTool.name })
                            do {
                                _ = try await call(promptTool.name, ["op": .string("set"), "text": .string("Stale writer")])
                                XCTFail("The replaced writer retained its discovery prompt")
                            } catch is MCPError {}
                        }
                        let activation = try XCTUnwrap(host.workspaceActivation)
                        _ = activation.activations.receiveWorkspaceSwitchNotification(WorkspaceModel(name: "Different presented workspace", repoPaths: []))
                        _ = activation.activations.receiveWorkspaceSwitchNotification(nil)
                        settings.prepareForWindowClose()
                        XCTAssertFalse(activation.isPresenterCurrent)
                        XCTAssertTrue(activation.owns(scope: host.scope, route: host.route))
                        let catalog = try await child.client.listTools()
                        let advertised = Set(catalog.tools.map(\.name))
                        XCTAssertTrue(advertised.isSuperset(of: ["prompt", "workspace_context", "manage_selection"]))
                        XCTAssertTrue(advertised.isDisjoint(with: ["file_actions", "context_builder", "ask_oracle"]))
                        let read = try await call("read_file", ["path": .string(witness.path)])
                        XCTAssertTrue(read.contains("savedHostNeedle"), read)
                        let tree = try await call("get_file_tree", ["type": .string("files")])
                        XCTAssertTrue(tree.contains("Witness.swift"), tree)
                        let search = try await call("file_search", ["pattern": .string("savedHostNeedle")])
                        XCTAssertTrue(search.contains("Witness.swift"), search)
                        // The discovery route must resolve the exact logical seed independently of graph readiness.
                        let structure = try await json("get_code_structure", [
                            "paths": .array([.string(witness.path)]), "signatures": .bool(false)
                        ])
                        let reply = try XCTUnwrap(structure.decode(ToolResultDTOs.CodeStructureReplyDTO.self))
                        let expectedSeed = "\(witness.deletingLastPathComponent().lastPathComponent)/\(witness.lastPathComponent)"
                        XCTAssertEqual(reply.roots.flatMap(\.seeds).map(\.path), [expectedSeed], "\(structure)")
                        let git = try await call("git", ["op": .string("status"), "repo_root": .string(witness.deletingLastPathComponent().path)])
                        XCTAssertTrue(git.contains("main"), git)
                        for (name, args): (String, [String: Value]) in [("ask_user", ["question": .string("Disabled"), "timeout_seconds": .int(1)]), ("prompt", ["op": .string("export")]), ("workspace_context", ["copy_preset": .string("manual")]), ("file_actions", ["action": .string("delete"), "path": .string(witness.path)]), ("context_builder", [:]), ("ask_oracle", ["message": .string("nested")]), ("apply_edits", ["path": .string(witness.path), "search": .string("42"), "replace": .string("0")])] {
                            do {
                                _ = try await call(name, args)
                                XCTFail("Discovery invoked \(name)")
                            } catch {}
                        }
                        let startingRevision = activation.savedContextRevision
                        let slice: (String) -> Value = { .array([.object(["path": .string(witness.path), "lines": .string($0)])]) }
                        for op in ["add", "preview", "remove"] {
                            let mixed = try await json("manage_selection", ["op": .string(op), "slices": slice("1-4,bad"), "strict": .bool(true)])
                            XCTAssertTrue(mixed.decode(ToolResultDTOs.SelectionReply.self)?.invalidPaths?.contains(where: { $0.contains("bad") }) == true)
                            do {
                                _ = try await call("manage_selection", ["op": .string(op), "slices": slice("bad"), "strict": .bool(true)])
                                XCTFail("An invalid-only slice was accepted for " + op)
                            } catch {}
                        }
                        let partial = try await json("manage_selection", ["op": .string("add"), "paths": .array([.string("Transient.swift")]), "slices": slice("bad"), "strict": .bool(true)])
                        XCTAssertTrue(partial.decode(ToolResultDTOs.SelectionReply.self)?.files?.contains(where: { $0.path.hasSuffix("Transient.swift") }) == true)
                        do {
                            _ = try await call("manage_selection", ["op": .string("set"), "slices": slice("1-4,bad"), "strict": .bool(true)])
                            XCTFail("Set accepted a partially invalid slice")
                        } catch {}
                        _ = try await call("manage_selection", ["op": .string("set"), "paths": .array([.string(witness.path + "#L1-4")])])
                        let singleLine = try await json("manage_selection", ["op": .string("preview"), "paths": .array([.string(witness.path + "#L2")]), "strict": .bool(true)])
                        let singleLineRanges = singleLine.decode(ToolResultDTOs.SelectionReply.self)?.files?.first { $0.path.hasSuffix("Witness.swift") }?.ranges
                        XCTAssertEqual(singleLineRanges?.map(\.startLine), [2])
                        XCTAssertEqual(singleLineRanges?.map(\.endLine), [2])
                        let overflow = String(Int.max) + "0"
                        let invalidInlineRemovals: [[String: Value]] = [overflow, "1-" + overflow, "1-2-3", "1-"].map { suffix in
                            ["op": .string("remove"), "paths": .array([.string(witness.path + "#L" + suffix)])]
                        }
                        let invalidStructuredRemoval: [String: Value] = [
                            "op": .string("remove"), "slices": .array([.object([
                                "path": .string(witness.path), "ranges": .array([.object(["start_line": .int(1), "end_line": .string(overflow)])])
                            ])])
                        ]
                        for var arguments in invalidInlineRemovals + [invalidStructuredRemoval] {
                            let invalidRemoval = try await json("manage_selection", arguments)
                            XCTAssertTrue(invalidRemoval.decode(ToolResultDTOs.SelectionReply.self)?.invalidPaths?.contains(where: { $0.contains("Invalid slice") }) == true)
                            arguments["strict"] = .bool(true)
                            do {
                                _ = try await call("manage_selection", arguments)
                                XCTFail("An invalid slice was accepted as a removal")
                            } catch {}
                        }
                        _ = try await call("manage_selection", ["op": .string("remove"), "slices": .array([.object(["path": .string(witness.path), "lines": .string("2-3")])])])
                        do {
                            _ = try await call("manage_selection", ["op": .string("set"), "paths": .array([.string("no-such-selected-file")]), "strict": .bool(true)])
                            XCTFail("Strict set replaced the staged selection")
                        } catch {}
                        _ = try await call("manage_selection", ["op": .string("preview"), "paths": .array([.string("Transient.swift")])])
                        for display in ["relative", "full"] {
                            let value = try await json("manage_selection", ["op": .string("get"), "view": .string("content"), "path_display": .string(display)])
                            let dto = try XCTUnwrap(value.decode(ToolResultDTOs.SelectionReply.self))
                            let file = try XCTUnwrap(dto.files?.first { $0.path.hasSuffix("Witness.swift") })
                            XCTAssertEqual(file.path.hasPrefix("/"), display == "full")
                            XCTAssertEqual(file.ranges?.map(\.startLine), [1, 4])
                            XCTAssertGreaterThan(dto.totalTokens ?? 0, 0)
                            let blocks = try XCTUnwrap(dto.blocks?.joined(separator: "\n"))
                            XCTAssertTrue(blocks.contains("savedHostNeedle"))
                            XCTAssertTrue(blocks.contains("fourth line"))
                            XCTAssertFalse(blocks.contains("third line"))
                        }
                        let tokens = try await json(snapshotTool.name, ["include": .array([.string("tokens")])])
                        let withTree = try await json(snapshotTool.name, ["include": .array([.string("tokens"), .string("tree")])])
                        XCTAssertEqual(try XCTUnwrap(tokens.objectValue?["token_stats"]), withTree.objectValue?["token_stats"])
                        XCTAssertGreaterThan(tokens.objectValue?["token_stats"]?.objectValue?["meta"]?.intValue ?? 0, 0)
                        XCTAssertNil(tokens.objectValue?["file_tree"])
                        XCTAssertNotNil(withTree.objectValue?["file_tree"])
                        XCTAssertEqual(activation.savedContextRevision, startingRevision)
                        checkNestedSurface = false
                    }
                    _ = try await call("manage_selection", ["op": .string("set"), "paths": .array([.string(witness.path)])])
                    _ = try await call("prompt", ["op": .string("set"), "text": .string(prompt)])
                    let snapshot = try await call("workspace_context", ["include": .array([.string("prompt"), .string("selection"), .string("tokens")])])
                    let ordinary = try await call("prompt", ["op": .string("get")])
                    if !prompt.isEmpty { XCTAssertTrue(ordinary.contains(prompt.components(separatedBy: "\n").last!), ordinary) }
                    if let expectedOverride { XCTAssertTrue(snapshot.contains(expectedOverride), snapshot) }
                    if prompt == "Provider failure after staging" { throw MCPError.invalidRequest("controlled discovery failure") }
                    if publishPatch {
                        let publication = try await json("git", ["op": .string("diff"), "artifacts": .bool(true), "scope": .string("selected")])
                        let primary = try XCTUnwrap(publication.objectValue?["primary_artifacts"]?.objectValue)
                        let map = try XCTUnwrap(primary["map"])
                        let selected = try await json("manage_selection", ["op": .string("get")])
                        XCTAssertTrue(try String(describing: selected).contains(XCTUnwrap(map.stringValue)))
                        let preview = try await json("manage_selection", ["op": .string("preview"), "paths": .array([map, .string("_git_data/missing")]), "strict": .bool(true)])
                        let partial = try XCTUnwrap(preview.decode(ToolResultDTOs.SelectionReply.self))
                        XCTAssertEqual(partial.files?.map(\.path), try [XCTUnwrap(map.stringValue)])
                        XCTAssertFalse(partial.invalidPaths?.isEmpty ?? true)
                        publishPatch = false
                    }
                    let totals = try await json("manage_selection", ["op": .string("get")])
                    let selectionReply = try XCTUnwrap(totals.decode(ToolResultDTOs.SelectionReply.self))
                    stagedFileTokens = selectionReply.tokenAccounting?.status == "incomplete" ? nil : selectionReply.totalTokens
                    XCTAssertTrue(snapshot.contains("Witness.swift"), snapshot)
                    if prompt == "Missing explicit selection fixture" {
                        let transient = witness.deletingLastPathComponent().appendingPathComponent("Transient.swift")
                        _ = try await call("manage_selection", ["op": .string("set"), "paths": .array([.string(transient.path)])])
                        try FileManager.default.removeItem(at: transient)
                    }
                    if authority.configuration.runBehavior.allowClarifyingQuestions, !testedEnabledQuestion {
                        testedEnabledQuestion = true
                        drainingChild = child
                        let session = try XCTUnwrap(host.scope.sessions.values.first)
                        question = Task { @MainActor in try await call("ask_user", ["question": .string("Which file?"), "timeout_seconds": .int(30)]) }
                        try await AsyncTestWait.waitUntil("question accepted before provider completion", timeout: 20) { session.pendingAskUser != nil }
                    }
                    if parkProvider {
                        parked = true
                        try await Task.sleep(for: .seconds(60))
                    }
                }
                if launches == 1 { provider.retry = replacement }
                if prompt.isEmpty { provider.assistantOutput = "Assistant fallback" }
                currentProvider = provider
                return provider
            }
            for (name, args): (String, [String: Value]) in [
                ("prompt", [:]), ("workspace_context", [:]), ("context_builder", ["context_id": .string(UUID().uuidString)]),
                ("context_builder", ["_tabID": .string(UUID().uuidString)]), ("context_builder", ["context_pack_ref": .string("direct-only")]),
                ("context_builder", ["export_response": .bool(true)])
            ] {
                do {
                    _ = try await invoke(name, args)
                    XCTFail("Unexpected admission of \(name) \(args)")
                } catch {}
            }
            do {
                _ = try await invoke("context_builder", ["response_type": .string("plan")])
                XCTFail("Unexpected admission of plan without an Oracle model")
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, ContextBuilderExecutionService.missingConfiguredOracleModelMessage)
                XCTAssertTrue(message?.contains("Select an Oracle model in Agent Models") == true)
                XCTAssertTrue(message?.contains("omit response_type, oracle_preset, and export_response") == true)
            }
            XCTAssertEqual(launches, 0)
            let single = try ModelPreset(name: "Builder single", modelStrings: [AIModel.gpt54Mini.rawValue])
            let grouped = try ModelPreset(name: "Builder group", modelStrings: [AIModel.gpt54Mini.rawValue, AIModel.gpt54.rawValue])
            ModelPresetsManager.shared.presets.append(contentsOf: [single, grouped])
            defer { ModelPresetsManager.shared.presets.removeAll { $0.id == single.id || $0.id == grouped.id } }
            config.oracleReconciliationGuidance = "Reconcile the successful adviser with the primary status."
            config.planningModelRaw = AIModel.gpt54Mini.rawValue
            global.setGlobalAgentModelsProfile(config, contextBuilderWriteIntent: .userInitiated)
            global.setMCPShowModelPresets(true, commit: false)
            global.setMCPTemporarilyDisablePresets(false, commit: false)
            var reviewExport: String?
            for mode: String? in [nil, "clarify", "question", "review", "plan"] {
                behavior.allowMCPClarifyingQuestions = mode == "clarify"
                global.setContextBuilderBehaviorSettings(behavior, commit: false)
                var args: [String: Value] = [:]
                args["response_type"] = mode.map(Value.string)
                if let mode { args["instructions"] = .string(mode == "clarify" ? "" : explicitDiscoveryInstructions) }
                if mode == "review" { args["export_response"] = .bool(true) }
                if mode == "question" { args["oracle_preset"] = .string(single.id.uuidString) }
                if mode == "plan" {
                    args["oracle_preset"] = .string(grouped.name)
                    args["export_response"] = .bool(true)
                }
                if mode == "review" {
                    let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: host.route.workspaceStorageDirectory)
                    let gitRoot = await activation.catalogFileLease?.resources.files.exactRootRef(path: directory.appendingPathComponent("_git_data").path, kind: .workspaceGitData)
                    XCTAssertNil(gitRoot)
                    let text = try String(contentsOf: witness, encoding: .utf8)
                    try (text + "// nested review evidence\n").write(to: witness, atomically: true, encoding: .utf8)
                    publishPatch = true
                }
                let revision = try XCTUnwrap(host.workspaceActivation).savedContextRevision
                if mode == "clarify" { prompt = initialPrompt + " after drain" }
                let task = Task { @MainActor in try await invoke("context_builder", args) }
                defer { task.cancel() }
                if mode == "clarify" {
                    try await AsyncTestWait.waitUntil("finalizer waiting for the accepted child response", timeout: 20) {
                        guard let snapshot = await drainingChild?.server.responseDeliverySnapshot() else { return false }
                        return snapshot.waiterCount > 0 && snapshot.pendingRequestCount > 0
                    }
                    XCTAssertEqual(host.workspaceActivation?.savedContextRevision, revision)
                    let session = try XCTUnwrap(host.scope.sessions.values.first)
                    let command = try host.scope.admit(session: session, expectedWorkspaceID: workspace.id)
                    let pending = try XCTUnwrap(session.pendingAskUser)
                    XCTAssertTrue(host.scope.installedInteractions?.skipAskUser(command: command, interactionID: pending.interaction.id) == true)
                    _ = try await question?.value
                    _ = await disposalGate.waitUntilEntered()
                    XCTAssertEqual(host.workspaceActivation?.savedContextRevision, revision + 1)
                    XCTAssertTrue(host.scope.settlement(for: session).blockers.contains(.provider))
                    XCTAssertNil(host.route.discoveryRun(.init(connectionID: drainingChild?.connectionID, clientName: nil, windowID: host.routeID)))
                    disposalGate.release()
                }
                let result = try await task.value
                let discoveryMessage = try XCTUnwrap(currentProvider?.message)
                let usesSavedInstructions = mode == nil || mode == "clarify"
                XCTAssertEqual(discoveryMessage.userMessage.contains(savedDiscoveryInstructions), usesSavedInstructions)
                XCTAssertEqual(discoveryMessage.userMessage.contains(explicitDiscoveryInstructions), !usesSavedInstructions)
                XCTAssertEqual(discoveryMessage.systemPrompt.contains("## Review Mode"), usesSavedInstructions || mode == "review")
                if mode == nil { XCTAssertEqual(host.workspaceActivation?.savedContextRevision, revision + 1) }
                let fields = try XCTUnwrap(result.objectValue)
                XCTAssertEqual(fields["status"], .string("completed"))
                XCTAssertEqual(fields["prompt"], .string(promptOverride))
                let committedTab = try await carrier()
                XCTAssertEqual(committedTab.promptText, prompt)
                XCTAssertEqual(committedTab.name, "Saved target")
                XCTAssertEqual(activation.savedTitle, initialTitle, "A prompt cannot rename a custom historical session")
                XCTAssertTrue(committedTab.contextOverrides.useOverridePrompt)
                XCTAssertEqual(committedTab.contextBuilder.instructions, savedDiscoveryInstructions)
                XCTAssertEqual(fields["total_tokens"]?.intValue, stagedFileTokens)
                if mode == "review" {
                    XCTAssertGreaterThan(try XCTUnwrap(fields["file_count"]?.intValue), 1)
                    let evidence = await transport.lastPromptEvidence
                    XCTAssertTrue(evidence.contains("nested review evidence"), evidence)
                    XCTAssertTrue(evidence.contains("_git_data"), evidence)
                } else { XCTAssertEqual(fields["file_count"], .int(1)) }
                if let mode, mode != "clarify" {
                    let response = try XCTUnwrap(fields[mode == "review" ? "review" : "plan"]?.objectValue)
                    XCTAssertTrue(response["response"]?.stringValue?.contains("Controlled Oracle reply") == true)
                    let chatID = try XCTUnwrap(response["chat_id"])
                    XCTAssertTrue(fields["follow_up_hint"]?.stringValue?.contains(chatID.stringValue ?? "") == true)
                    let log = try await invoke("oracle_chat_log", ["chat_id": chatID])
                    XCTAssertFalse(log.objectValue?["messages"]?.arrayValue?.isEmpty ?? true)
                    let continuation = try await invoke("ask_oracle", ["chat_id": chatID, "message": .string("Continue this Context Builder conversation")])
                    XCTAssertEqual(continuation.objectValue?["chat_id"], chatID)
                    if mode == "review" { reviewExport = try XCTUnwrap(fields["oracle_export_path"]?.stringValue) }
                    if mode == "question" {
                        _ = try await invoke("manage_selection", ["op": .string("set"), "paths": .array([.string(witness.path)])])
                        let fresh = try await invoke("ask_oracle", ["message": .string("Independently investigate the finding"), "model": .string(AIModel.gpt54Mini.rawValue), "additional_oracles": .array([])])
                        XCTAssertNotEqual(try XCTUnwrap(fresh.objectValue?["chat_id"]), chatID)
                        let synthesis = try XCTUnwrap(fresh.objectValue?["response"]?.stringValue)
                        XCTAssertEqual(synthesis, "Witness.swift defines savedHostNeedle.")
                        let report = witness.deletingLastPathComponent().appendingPathComponent("investigation.md")
                        _ = try await invoke("file_actions", ["action": .string("create"), "path": .string(report.path), "content": .string("# Conclusions\n" + synthesis)])
                        XCTAssertEqual(try String(contentsOf: report, encoding: .utf8), "# Conclusions\n" + synthesis)
                    }
                    if mode == "plan" {
                        XCTAssertEqual(response["oracle_results"]?.arrayValue?.count, 2)
                        let path = try XCTUnwrap(fields["oracle_export_path"])
                        let exported = try await invoke("read_file", ["path": path])
                        XCTAssertTrue(exported.objectValue?["content"]?.stringValue?.contains("Controlled Oracle reply") == true)
                        let complete = try XCTUnwrap(exported.objectValue)
                        XCTAssertEqual(complete["first_line"], .int(1))
                        XCTAssertEqual(complete["last_line"], complete["total_lines"])
                        let baseline = try XCTUnwrap(complete["content"]?.stringValue)
                        let critique = try await invoke("ask_oracle", ["message": .string("Critique the proposed plan"), "attachments": .array([.object(["path": path])]), "model": .string(AIModel.gpt54Mini.rawValue), "additional_oracles": .array([])])
                        let feedback = try XCTUnwrap(critique.objectValue?["response"]?.stringValue)
                        XCTAssertTrue(feedback.contains("both Oracle recommendations"))
                        let final = witness.deletingLastPathComponent().appendingPathComponent("plans/plan.md")
                        let plan = baseline + "\n## Verification\n" + feedback
                        _ = try await invoke("file_actions", ["action": .string("create"), "path": .string(final.path), "content": .string(plan), "if_exists": .string("overwrite")])
                        let retained = try await invoke("read_file", ["path": .string(final.path)])
                        XCTAssertEqual(retained.objectValue?["content"]?.stringValue, plan)
                        let absolute = try XCTUnwrap(path.stringValue)
                        XCTAssertTrue(absolute.hasPrefix(witness.deletingLastPathComponent().path + "/"))
                        let lease = try XCTUnwrap(host.workspaceActivation?.catalogFileLease)
                        let rootID = try XCTUnwrap(lease.roots.first?.id)
                        let serviceValue = await lease.resources.files.fileSystemServiceForTesting(rootID: rootID)
                        let service = try XCTUnwrap(serviceValue)
                        let trashReceipt = OSAllocatedUnfairLock<URL?>(initialState: nil)
                        defer { if let url = trashReceipt.withLock({ $0 }) { try? FileManager.default.removeItem(at: url) } }
                        await service.setMoveItemToTrashIOForTesting { url in
                            var trashed: NSURL?
                            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                            let item = try XCTUnwrap(trashed) as URL
                            trashReceipt.withLock { $0 = item }
                            return item
                        }
                        let deleted = try await invoke("file_actions", ["action": .string("delete"), "path": path])
                        XCTAssertEqual(deleted.objectValue?["mutation_state"], .string("applied"))
                        XCTAssertFalse(FileManager.default.fileExists(atPath: absolute))
                        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), plan)
                        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(trashReceipt.withLock { $0 }).path))
                        await service.setMoveItemToTrashIOForTesting(nil)
                        let selected = try await invoke("manage_selection", ["op": .string("get"), "path_display": .string("full")])
                        XCTAssertFalse(try XCTUnwrap(selected.objectValue?["files"]?.arrayValue).contains { $0.objectValue?["path"] == path })
                    }
                } else {
                    XCTAssertNil(fields["plan"])
                    XCTAssertNil(fields["review"])
                }
            }
            prompt = "Provider failure after staging"
            let beforeFailure = try await carrier()
            let failed = try await invoke("context_builder", ["response_type": .string("review")])
            XCTAssertTrue(failed.objectValue?["status"]?.stringValue?.contains("failed: ") == true)
            XCTAssertTrue(failed.objectValue?["status"]?.stringValue?.contains("controlled discovery failure") == true)
            XCTAssertEqual(failed.objectValue?["prompt"], .string(promptOverride))
            XCTAssertEqual(failed.objectValue?["file_count"], .int(beforeFailure.selection.selectedPaths.count))
            XCTAssertNil(failed.objectValue?["review"])
            let afterFailure = try await carrier()
            XCTAssertEqual(beforeFailure, afterFailure)

            let beforeCancel = await activation.authority.canonicalWorkspaceSnapshot(workspace.id)
            let baseline = try XCTUnwrap(beforeCancel)
            let committed = try XCTUnwrap(activation.executionTab(in: baseline, command: command))
            prompt = "Cancelled draft"
            parkProvider = true
            let cancelled = Task { try await invoke("context_builder", [:]) }
            defer { cancelled.cancel() }
            try await AsyncTestWait.waitUntil("nested discovery staged a prompt", timeout: 20) { parked }
            XCTAssertEqual(activation.executionTab(in: baseline, command: command)?.promptText, committed.promptText)
            XCTAssertTrue(host.scope.settlement(for: command.writer.session).blockers.contains(.provider))
            cancelled.cancel()
            do { _ = try await cancelled.value
                XCTFail("Cancelled discovery committed")
            } catch {}
            XCTAssertTrue(host.route.contextBuilderRuns.isEmpty)
            XCTAssertEqual(activation.executionTab(in: baseline, command: command)?.promptText, committed.promptText)
            XCTAssertEqual(activation.executionTab(in: baseline, command: command)?.contextOverrides, committed.contextOverrides)
            XCTAssertTrue(committed.contextOverrides.useOverridePrompt)
            parkProvider = false
            prompt = ""
            let fallback = try await invoke("context_builder", [:])
            XCTAssertEqual(fallback.objectValue?["prompt"], .string("Assistant fallback"))
            let afterFallback = try await carrier()
            XCTAssertEqual(afterFallback.promptText, "Assistant fallback")
            XCTAssertFalse(afterFallback.contextOverrides.useOverridePrompt)
            expectedOverride = nil
            do {
                _ = try await invoke("context_builder", ["response_type": .string("question")])
                XCTFail("The saved discovery instructions cannot become the follow-up question")
            } catch let MCPError.invalidParams(message) {
                XCTAssertTrue(message?.contains("only copied discovery output is available and no independent caller task was provided") == true)
            }
            prompt = "Missing explicit selection fixture"
            let missing = try await invoke("context_builder", [:])
            XCTAssertTrue(missing.objectValue?["token_note"]?.stringValue?.contains("Transient.swift") == true)
            XCTAssertTrue(missing.objectValue?["selection"]?.stringValue?.contains("Transient.swift") == true)
            XCTAssertNil(missing.objectValue?["total_tokens"])
            for (mode, status) in [("plan", "failed"), ("review", "cancelled")] {
                prompt = status + " primary fixture"
                let result = try await invoke("context_builder", ["response_type": .string(mode), "oracle_preset": .string(grouped.name), "export_response": .bool(true)])
                let fields = try XCTUnwrap(result.objectValue)
                let group = try XCTUnwrap(fields[mode]?.objectValue)
                XCTAssertNil(group["response"]?.stringValue)
                XCTAssertEqual(group["oracle_reconciliation_guidance"]?.stringValue, config.oracleReconciliationGuidance)
                let lanes = try XCTUnwrap(group["oracle_results"]?.arrayValue)
                XCTAssertEqual(lanes.map { $0.objectValue?["status"]?.stringValue }, [status, "completed"])
                let ids = try lanes.map { try XCTUnwrap($0.objectValue?["chat_id"]?.stringValue) }
                XCTAssertEqual(group["chat_id"]?.stringValue, ids.first)
                XCTAssertTrue(fields["follow_up_hint"]?.stringValue?.contains(ids[0]) == true)
                XCTAssertEqual(group["errors"]?.arrayValue?.count, 1)
                let exported = try await invoke("read_file", ["path": XCTUnwrap(fields["oracle_export_path"])])
                let markdown = try XCTUnwrap(exported.objectValue?["content"]?.stringValue)
                XCTAssertTrue(markdown.contains("Controlled Oracle reply"))
                XCTAssertTrue(markdown.contains(status))
            }
            XCTAssertTrue(testedEnabledQuestion)
            prompt = "Hold the Context Builder review"
            let review = Task { try await invoke("context_builder", ["response_type": .string("review")]) }
            defer { review.cancel() }
            try await AsyncTestWait.waitUntil("review transport received the authorized selection", timeout: 20) { await transport.isWaitingForSwitch }
            _ = try await invoke("manage_selection", ["op": .string("clear")])
            await transport.finishSwitch()
            do {
                _ = try await review.value
                XCTFail("Review accepted an obsolete selection revision")
            } catch let error as MCPFileToolAuthorityFailure { XCTAssertEqual(error, .superseded) }
            _ = try await invoke("manage_selection", ["op": .string("set"), "paths": .array([.string(witness.path)])])
            return try XCTUnwrap(reviewExport)
        }
    }
#endif
