import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptShared
import RepoPromptVCS
import XCTest

final class AgentModeMCPToolAdvertisementPolicyTests: XCTestCase {
    func testDelegationAdvertisementRequiresTopLevelNonExploreControl() {
        let roleCases: [(AgentModelCatalog.TaskLabelKind, String)] = [
            (.pair, "Pair"),
            (.engineer, "Engineer"),
            (.design, "Design")
        ]

        for (role, label) in roleCases {
            XCTAssertTrue(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentRun,
                    taskLabelKind: role,
                    allowsAgentExternalControlTools: true
                ),
                "\(label) top-level agent_run"
            )
            XCTAssertTrue(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentManage,
                    taskLabelKind: role,
                    allowsAgentExternalControlTools: true
                ),
                "\(label) top-level agent_manage"
            )
            XCTAssertTrue(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentExplore,
                    taskLabelKind: role,
                    allowsAgentExternalControlTools: true
                ),
                "\(label) top-level agent_explore"
            )

            XCTAssertFalse(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentRun,
                    taskLabelKind: role,
                    allowsAgentExternalControlTools: false
                ),
                "\(label) nested agent_run"
            )
            XCTAssertFalse(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentManage,
                    taskLabelKind: role,
                    allowsAgentExternalControlTools: false
                ),
                "\(label) nested agent_manage"
            )
            XCTAssertTrue(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentExplore,
                    taskLabelKind: role,
                    allowsAgentExternalControlTools: false
                ),
                "\(label) nested agent_explore"
            )
        }

        for allowsExternalControl in [false, true] {
            XCTAssertFalse(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentRun,
                    taskLabelKind: .explore,
                    allowsAgentExternalControlTools: allowsExternalControl
                )
            )
            XCTAssertFalse(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentManage,
                    taskLabelKind: .explore,
                    allowsAgentExternalControlTools: allowsExternalControl
                )
            )
            XCTAssertFalse(
                AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                    toolName: MCPWindowToolName.agentExplore,
                    taskLabelKind: .explore,
                    allowsAgentExternalControlTools: allowsExternalControl
                )
            )
        }
    }

    func testDirectConnectionDoesNotAdvertiseExploreControl() {
        XCTAssertTrue(
            AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                toolName: MCPWindowToolName.agentRun,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: false
            )
        )
        XCTAssertTrue(
            AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                toolName: MCPWindowToolName.agentManage,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: false
            )
        )
        XCTAssertFalse(
            AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                toolName: MCPWindowToolName.agentExplore,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: false
            )
        )
    }
}

@MainActor
final class AgentSessionLinkToolSchemaCacheTests: XCTestCase {
    #if DEBUG
        @MainActor
        func testParallelPhysicalAndIndependentToolsList() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let manager = fixture.networkManager
                let runtime = AppDomainRuntimeComposition.shared.runtime
                let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime)
                var agent: PersistentMCPTestEndpoint?
                func cleanup() async {
                    if let agent {
                        agent.client.close()
                        await agent.connectionManager.stop()
                        await manager.debugRemoveConnection(agent.connectionID)
                        await manager.debugClearPersistedRoutingState(for: agent.clientName)
                    }
                    await route.close()
                    await fixture.cleanup()
                }
                do {
                    try await route.registerHostCapabilities(service: fixture.contextA.window.mcpServer.service, workspaceID: fixture.contextA.workspaceID)
                    let physical = try fixture.endpointA()
                    await manager.debugSetConnectionWindowForTesting(connectionID: physical.connectionID, windowID: fixture.contextA.window.windowID)
                    let endpoint = try await PersistentMCPTestEndpoint.make(label: "independent-catalog", networkManager: manager, requiredToolNames: ["bind_context"])
                    agent = endpoint
                    await manager.debugSetConnectionWindowForTesting(connectionID: endpoint.connectionID, windowID: route.identity.routeID)
                    let disabled = ToolAvailabilityStore.shared.disabledTools
                    for client in [endpoint, physical, endpoint] {
                        let response = try await client.client.request(method: "tools/list", params: [:])
                        let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                        let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
                        let names = Set(tools.compactMap { $0["name"] as? String })
                        XCTAssertTrue(names.contains("bind_context"))
                        let manage = try XCTUnwrap(tools.first { ($0["name"] as? String) == "agent_manage" })
                        let schema = try XCTUnwrap(manage["inputSchema"] as? [String: Any])
                        let fields = try XCTUnwrap(schema["properties"] as? [String: Any])
                        let ops = try XCTUnwrap((fields["op"] as? [String: Any])?["enum"] as? [String])
                        XCTAssertNil(fields["action"])
                        XCTAssertFalse(ops.contains("cleanup_subagents"))
                        XCTAssertFalse(try XCTUnwrap(manage["description"] as? String).contains("cleanup_subagents"))
                        if client === endpoint {
                            XCTAssertTrue(names.isDisjoint(with: ["oracle_send", "prompt", "workspace_context"]))
                            XCTAssertTrue(names.isSuperset(of: ["context_builder", "file_actions"]))
                            XCTAssertEqual(ops, ["list_agents", "list_workflows"])
                        } else {
                            XCTAssertTrue(names.isSuperset(of: ["context_builder", "oracle_send", "prompt"]))
                            XCTAssertTrue(ops.contains("create_session"))
                            XCTAssertTrue(ops.contains("cleanup_sessions"))
                        }
                    }
                    XCTAssertEqual(ToolAvailabilityStore.shared.disabledTools, disabled)
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    #endif

    @MainActor
    func testSessionAdminCatalogIncludesWorkspaceOpenOnBothRoutes() async throws {
        #if DEBUG
            let full = MCPDomainSessionAdminToolDefinition.definition
            let canonical = try XCTUnwrap(full.inputSchema.objectValue?["properties"]?.objectValue)
            let independent = MCPIndependentHostCapabilities.independentRouteToolSupport
            let manager = ServerNetworkManager()
            for support in [independent, .unrestricted, independent] {
                let actual = try await manager.debugCachedToolSchema(
                    definition: full, purpose: .agentModeRun, surface: .full, routeToolSupport: support
                )
                let fields = try XCTUnwrap(actual.objectValue?["properties"]?.objectValue)
                let operations = try XCTUnwrap(fields["op"]?.objectValue?["enum"]?.arrayValue)
                XCTAssertTrue(support.supports(toolName: full.name, operation: "open_workspace"))
                XCTAssertTrue(operations.contains(.string("open_workspace")))
                XCTAssertEqual(fields, canonical)
                XCTAssertEqual(support.project(full).description, full.description)
            }
        #endif
    }

    @MainActor
    func testInterleavedPhysicalAndIndependentAgentManageSchemas() async throws {
        #if DEBUG
            let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "agent_manage"))
            let independent = MCPIndependentHostCapabilities.independentRouteToolSupport
            for order: [MCPRouteToolSupport] in [[independent, .unrestricted, independent], [.unrestricted, independent, .unrestricted]] {
                let manager = ServerNetworkManager()
                for support in order {
                    let actual = try await manager.debugCachedToolSchema(definition: full, purpose: .agentModeRun, surface: .full, routeToolSupport: support)
                    XCTAssertEqual(actual, support.project(full).inputSchema)
                    let fields = try XCTUnwrap(actual.objectValue?["properties"]?.objectValue)
                    XCTAssertEqual(fields["model_parameters"] != nil, support == .unrestricted)
                    XCTAssertEqual(fields["action"] != nil, support == .unrestricted)
                    XCTAssertEqual(fields["op"]?.objectValue?["enum"]?.arrayValue?.contains(.string("cleanup_subagents")), support == .unrestricted)
                }
            }
        #endif
    }

    func testAgentManageSchemaCacheDoesNotShareCleanupAcrossPhysicalRouteEligibility() async throws {
        #if DEBUG
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "owned-subagent-schema-test", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            defer { try? FileManager.default.removeItem(at: directory) }
            let registry = runtime.toolRegistry
            let host = runtime.domainHost
            let name = MCPWindowToolName.agentManage
            let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
            _ = try await registry.register(registrationID: .init(), scope: .window(id: 1), bindings: [.init(definition: full) { _ in .null }])
            let policy = MCPDomainClientPolicySnapshot(
                restrictedToolNames: [], additionalToolNames: [], role: .direct, allowsAgentExternalControlTools: false
            )
            let manager = ServerNetworkManager(domainHost: host)
            for active in [true, false, true, false] {
                let catalog = await host.advertisedCatalog(.init(
                    isGloballyEnabled: true, disabledToolNames: [], policy: policy, hasActiveAgentRoute: active
                ))
                let definition = try XCTUnwrap(catalog.definitions.first { $0.name == name })
                let schema = try await manager.debugCachedToolSchema(definition: definition, purpose: .agentModeRun, surface: .full)
                XCTAssertEqual(schema, definition.inputSchema)
                XCTAssertEqual(schema.objectValue?["properties"]?.objectValue?["action"] != nil, active)
            }
        #endif
    }

    @MainActor
    func testFileActionCacheSeparatesAllowedParametersInBothOrders() async throws {
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "file_actions"))
        let base: Set = ["action", "path", "new_path"]
        for order in [[base, base.union(["operation_id"])], [base.union(["operation_id"]), base]] {
            let manager = ServerNetworkManager()
            for parameters in order {
                let support = MCPRouteToolSupport.restricted(
                    supportedToolNames: ["file_actions"],
                    projections: ["file_actions": .init(operations: ["move"], allowedParameters: parameters)]
                )
                let schema = try await manager.debugCachedToolSchema(definition: definition, purpose: .agentModeRun, surface: .full, routeToolSupport: support)
                let fields = try XCTUnwrap(schema.objectValue?["properties"]?.objectValue)
                XCTAssertEqual(Set(fields.keys), parameters)
                XCTAssertEqual(fields["action"]?.objectValue?["enum"], .array([.string("move")]))
                XCTAssertEqual(schema.objectValue?["required"], .array([.string("action"), .string("path")]))
                XCTAssertTrue(support.supports(toolName: "file_actions", operation: "RENAME"))
                XCTAssertFalse(support.supports(toolName: "file_actions", operation: "delete"))
            }
        }
    }

    func testInterleavedSessionsAndRoleTransitionsDoNotReuseOtherSurfaceSchema() async throws {
        #if DEBUG
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentSessionLink))
            let reduced = AgentSessionLinkToolSurface.overseenOnly.project(full)
            // Same tool and run purpose across sessions, including promotion and later unlink.
            // Both cache population orders must work without a cache-wide invalidation.
            for surface: AgentSessionLinkToolSurface in [.overseenOnly, .full, .overseenOnly, .full] {
                let actual = try await manager.debugCachedToolSchema(
                    definition: full, purpose: .agentModeRun, surface: surface
                )
                XCTAssertEqual(actual, surface == .full ? full.inputSchema : reduced.inputSchema)
            }
            let otherManager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            for surface: AgentSessionLinkToolSurface in [.full, .overseenOnly, .full] {
                let actual = try await otherManager.debugCachedToolSchema(
                    definition: full, purpose: .agentModeRun, surface: surface
                )
                XCTAssertEqual(actual, surface == .full ? full.inputSchema : reduced.inputSchema)
            }
        #else
            throw XCTSkip("Production cache testing seam is DEBUG-only")
        #endif
    }
}

#if DEBUG
    /// Uses the existing conductor test-env passthrough; no developer-tool configuration changes.
    enum DiscoveryArtifactConfiguration {
        static var options: [String: String] {
            guard let raw = ProcessInfo.processInfo.environment["RPCE_RUN_SCALE_TESTS"],
                  let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: String]
            else { return [:] }
            return object
        }

        static var directory: String? {
            options["artifactDirectory"]
        }

        static var isBaseline: Bool {
            options["baseline"] == "true"
        }
    }

    /// One bounded actual Agent socket workload with the same measured request population as the baseline.
    @MainActor
    final class AgentSessionLinkCatalogScaleTests: XCTestCase {
        func testWarmActualRouteCatalogAtApprovedScale() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseScale()
            }
        }

        private func exerciseScale() async throws {
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let manager = ServerNetworkManager.shared
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            var windows: [WindowState] = []
            var registrations: [MCPDomainToolRegistrationResult] = []
            var sessions: [(WindowState, AgentTabSession)] = []
            var connections: [PersistentMCPTestEndpoint] = []
            var workspaces: [(DomainWorkspaceAuthorityClient, WorkspaceModel, URL)] = []
            var attempts: [(AgentTabSession, AgentRunOwnership)] = []
            var policies: [MCPRunRoutingCleanupReceipt] = []
            var grants: [DomainAgentSessionLinkReference] = []
            let candidate = !DiscoveryArtifactConfiguration.isBaseline
            let cleanup: @MainActor () async -> Void = {
                AgentSessionLinkCatalogReadProbe.enabled = false
                for grant in grants {
                    await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation)
                }
                for connection in connections {
                    connection.client.close()
                    await connection.connectionManager.stop()
                    await manager.debugRemoveConnection(connection.connectionID)
                }
                for policy in policies {
                    await manager.cleanupRunRoutingState(ownedBy: policy)
                }
                for (session, attempt) in attempts {
                    _ = session.endRunAttempt(ifCurrent: attempt, source: "scale fixture cleanup")
                }
                for window in windows {
                    await window.agentModeViewModel.test_retireAndCancelFixture()
                    await window.tearDown()
                    WindowStatesManager.shared.unregisterWindowState(window)
                }
                for (authority, workspace, fileURL) in workspaces {
                    let deleted = await authority.delete(workspaceID: workspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied)
                    let directory = fileURL.deletingLastPathComponent()
                    if FileManager.default.fileExists(atPath: directory.path) {
                        do { try FileManager.default.removeItem(at: directory) }
                        catch { XCTFail("Remove catalog scale fixture storage: \(error)") }
                    }
                }
                for registration in registrations {
                    await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                }
            }
            do {
                for index in 0 ..< 3 {
                    let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                    windows.append(window)
                    WindowStatesManager.shared.registerWindowState(window)
                    try await registrations.append(AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService))
                    await window.workspaceManager.awaitInitialized()
                    var workspace = WorkspaceModel(name: "Scale window \(index)", repoPaths: [])
                    workspace.composeTabs = (0 ..< 100).map {
                        ComposeTabState(id: UUID(), name: "Scale chat \($0)", activeAgentSessionID: UUID())
                    }
                    workspace.activeComposeTabID = workspace.composeTabs.first?.id
                    let workspaceAuthority = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                    let fileURL = window.workspaceManager.workspaceFileURL(for: workspace)
                    let created = try await workspaceAuthority.create(workspace, fileURL: fileURL)
                    _ = try XCTUnwrap(created.disposition == .applied ? created : nil)
                    workspaces.append((workspaceAuthority, workspace, fileURL))
                    for tab in workspace.composeTabs {
                        let persisted = try AgentSession(id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: workspace.id, composeTabID: tab.id, name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue, autoWakeOnOversightUpdates: false)
                        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
                    }
                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                    let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                    XCTAssertTrue(switched.didSwitch)
                    let vm = window.agentModeViewModel
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    _ = try XCTUnwrap(adopted ? vm.runtimeHost : nil)
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                    for tab in workspace.composeTabs {
                        let session = await vm.ensureSessionReady(tabID: tab.id, reconnectActiveProviders: false)
                        _ = try XCTUnwrap(
                            session.permitsBoundOperationAndSave ? session : nil,
                            "Scale participants must be restored before installing monitor grants"
                        )
                        sessions.append((window, session))
                    }
                }
                WindowStatesManager.shared.attachAgentSessionLinkBridge()
                let participants = [0, 100, 200, 1, 201, 2, 202, 101, 102, 203, 3, 103, 204, 104, 205].map { sessions[$0] }
                // Exactly four outbound owners and ten grants; endpoint 1 is both-direction.
                for (source, target) in [(0, 4), (0, 1), (1, 5), (1, 6), (2, 7), (2, 8), (2, 9), (3, 10), (3, 11), (3, 12)] {
                    let sourceID = try XCTUnwrap(participants[source].1.activeAgentSessionID)
                    let targetID = try XCTUnwrap(participants[target].1.activeAgentSessionID)
                    guard case .added = await bridge.addMonitorLink(observerSessionID: sourceID, rawTargetSessionID: targetID.uuidString) else {
                        throw MCPError.internalError("Scale setup grant failed")
                    }
                    let inventory = await authority.links(forObserver: sourceID)
                    let item = try XCTUnwrap(inventory.items.first { $0.targetSessionID == targetID })
                    grants.append(.init(linkID: item.linkID, generation: item.generation))
                }
                await manager.setEnabled(true)
                // Identical warm request population on both heads, including an excluded route.
                for index in [0, 1, 4, 13, 14] {
                    let (window, session) = participants[index]
                    let runID = UUID()
                    let clientName = [1, 4, 13].contains(index) ? AgentProviderKind.codexMCPClientID : AgentProviderKind.claudeMCPClientID
                    session.installRunID(runID)
                    attempts.append((session, session.beginRunAttempt(source: "scale catalog fixture")))
                    let host = window.agentModeViewModel.runtimeHost
                    XCTAssertNotEqual(host.routeID, window.windowID)
                    let policy = await manager.installClientConnectionPolicy(
                        for: clientName, windowID: host.routeID,
                        restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                        reason: "Bounded role catalog scale", ttl: 60, tabID: session.tabID,
                        runID: runID, additionalTools: nil, purpose: .agentModeRun,
                        taskLabelKind: index == 14 ? .explore : nil, allowsAgentExternalControlTools: false,
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource
                    )
                    try policies.append(XCTUnwrap(policy))
                    try await connections.append(PersistentMCPTestEndpoint.make(
                        label: "scale-\(index)", networkManager: manager,
                        clientName: clientName, requiredToolNames: [MCPWindowToolName.readFile]
                    ))
                }
                for index in 0 ..< 10 {
                    _ = try await definitions(connections[index % connections.count])
                }
                let readsBefore = AgentSessionLinkCatalogReadProbe.snapshot
                let roleReadsBefore = AgentSessionLinkCatalogReadProbe.roleSnapshot
                let hydrationBefore = await manager.debugCatalogHydrationWorkCount
                AgentSessionLinkCatalogReadProbe.enabled = true
                let clock = ContinuousClock()
                var samples: [Double] = []
                for index in 0 ..< 100 {
                    let start = clock.now
                    _ = try await definitions(connections[index % connections.count])
                    samples.append(milliseconds(start.duration(to: clock.now)))
                }
                AgentSessionLinkCatalogReadProbe.enabled = false
                let readsAfter = AgentSessionLinkCatalogReadProbe.snapshot
                let roleReadsAfter = AgentSessionLinkCatalogReadProbe.roleSnapshot
                let hydrationAfter = await manager.debugCatalogHydrationWorkCount
                XCTAssertEqual(roleReadsAfter, roleReadsBefore, "No census/location/provider availability/subagent reads in catalog role lookup")
                XCTAssertEqual(hydrationAfter, hydrationBefore, "Installed warm route must not enter persisted hydration")
                let sorted = samples.sorted()
                // Shared CI timing varies; gate pathological stalls, not the isolated performance budget.
                XCTAssertLessThanOrEqual(sorted[94], 500, "Warm catalog p95 must stay below the CI pathology ceiling")
                print("ROLE_CATALOG_SCALE candidate=\(candidate) chats=300 windows=3 overseers=4 links=10 warm=10 requests=100 p50_ms=\(sorted[49]) p95_ms=\(sorted[94]) max_ms=\(sorted[99]) reads=\(zip(readsAfter, readsBefore).map { $0.0 - $0.1 }) role_reads=\(zip(roleReadsAfter, roleReadsBefore).map { $0.0 - $0.1 }) hydration=\(hydrationAfter - hydrationBefore) raw_ms=\(samples)")
                if let directory = DiscoveryArtifactConfiguration.directory {
                    let root = URL(fileURLWithPath: directory, isDirectory: true)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    let report: [String: Any] = ["candidate": candidate, "samples_ms": samples, "p50_ms": sorted[49], "p95_ms": sorted[94], "max_ms": sorted[99], "reads": zip(readsAfter, readsBefore).map { $0.0 - $0.1 }, "hydration": hydrationAfter - hydrationBefore, "role_reads": zip(roleReadsAfter, roleReadsBefore).map { $0.0 - $0.1 }]
                    try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: root.appendingPathComponent("scale.json"))
                }
                // One role table; captures are actual returned definitions, not source projection.
                for (index, role) in ["outbound", "both", "inbound", "plain", "excluded"].enumerated() {
                    let tools = try await definitions(connections[index], wireCaptureName: role)
                    try capture(tools, name: role)
                    let link = tools.first { $0["name"] as? String == "agent_session_link" }
                    let bootstrap = tools.contains { $0["name"] as? String == "become_overseer" }
                    XCTAssertEqual(link != nil, index < 3, role)
                    // Targeted bootstrap stays discoverable for eligible linked/activated roles;
                    // the excluded role and disabled experiment still must not receive it.
                    XCTAssertEqual(bootstrap, candidate && index < 4, role)
                    if index == 2, candidate { XCTAssertEqual(operations(link), ["set_waiting_on", "request_attention", "message_overseer", "create_lane"]) }
                    if index < 2 || (index == 2 && !candidate) { XCTAssertGreaterThan(operations(link).count, 4, role) }
                }
                let external = try await PersistentMCPTestEndpoint.make(label: "scale-external", networkManager: manager, clientName: "scale-external", requiredToolNames: [MCPWindowToolName.readFile])
                connections.append(external)
                await manager.debugSetAdditionalTools(for: external.connectionID, additionalTools: ["agent_session_link"])
                let externalTools = try await definitions(external, wireCaptureName: "external")
                try capture(externalTools, name: "external")
                XCTAssertGreaterThan(operations(externalTools.first { $0["name"] as? String == "agent_session_link" }).count, 4)
                XCTAssertFalse(externalTools.contains { $0["name"] as? String == "become_overseer" })
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }

        private func definitions(_ connection: PersistentMCPTestEndpoint, wireCaptureName: String? = nil) async throws -> [[String: Any]] {
            let response = try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2)
            if let name = wireCaptureName, let directory = DiscoveryArtifactConfiguration.directory {
                try Data(response.rawJSON.utf8).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + "-wire.json"))
            }
            let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
            return try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        }

        private func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }

        private func operations(_ tool: [String: Any]?) -> [String] {
            let schema = tool?["inputSchema"] as? [String: Any]
            let properties = schema?["properties"] as? [String: Any]
            return (properties?["op"] as? [String: Any])?["enum"] as? [String] ?? []
        }

        private func capture(_ tools: [[String: Any]], name: String) throws {
            guard let directory = DiscoveryArtifactConfiguration.directory else { return }
            let family = tools.filter { ["agent_session_link", "become_overseer"].contains($0["name"] as? String ?? "") }
            let data = try JSONSerialization.data(withJSONObject: family, options: [.sortedKeys, .withoutEscapingSlashes])
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".json"))
        }
    }
#endif

@MainActor
final class AgentWorktreePlacementPolicyTests: XCTestCase {
    #if DEBUG
        func testRegisteredAppToolsAdvertiseManagedCreationWithoutPromptHistory() async throws {
            // Materialize the real window catalog: provider -> binder -> canonical
            // registration -> JSONSchema projection, with no conversation history.
            try await ContextBuilderMultiRootDiscoveryDriver.withDriver { driver in
                let tools = await driver.window.mcpServer.windowMCPTools
                for (name, pathKey) in [("manage_worktree", "path"), ("agent_run", "worktree_path")] {
                    let tool = try XCTUnwrap(tools.first { $0.name == name })
                    XCTAssertTrue(tool.description.components(separatedBy: "\n")[0].contains(".repoprompt-worktrees"), name)
                    XCTAssertTrue(tool.description.contains("unless the user explicitly requests that location"), name)
                    // Inspect the actual advertised schema, not domainBinding(),
                    // which would look up the canonical definition again.
                    let schema = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(tool.inputSchema))
                    let properties = try XCTUnwrap(schema.objectValue?["properties"]?.objectValue)
                    let help = try XCTUnwrap(properties[pathKey]?.objectValue?["description"]?.stringValue)
                    XCTAssertTrue(help.contains(".repoprompt-worktrees"), name)
                    XCTAssertTrue(help.contains("omit"), name)
                }
            }
        }
    #endif

    func testEveryAgentRoleAndProviderReceivesTemporaryLocationAndRefusalPolicy() {
        let roles: [AgentModelCatalog.TaskLabelKind?] = [nil, .explore, .engineer, .pair, .design]
        let providers: [AgentProviderKind?] = [nil] + AgentProviderKind.allCases.map { Optional($0) }
        for role in roles {
            for provider in providers {
                for codeMapsDisabled in [false, true] {
                    let context = "role=\(String(describing: role)), provider=\(String(describing: provider)), codeMapsDisabled=\(codeMapsDisabled)"
                    let prompt = SystemPromptService.agentModePrompt(
                        agentKind: provider,
                        taskLabelKind: role,
                        codeMapsDisabled: codeMapsDisabled
                    )
                    XCTAssertEqual(prompt.components(separatedBy: "**Worktree Placement**").count, 2, context)
                    for location in ["`/tmp`", "`/private/tmp`", "`/var/tmp`", "`$TMPDIR`", "`/var/folders`", "symlink aliases"] {
                        XCTAssertTrue(prompt.contains(location), "\(context): missing \(location)")
                    }
                    XCTAssertTrue(prompt.contains("unless the user explicitly requests that location in the current conversation"), context)
                    XCTAssertTrue(prompt.contains("memories, and examples do not authorize"), context)
                    XCTAssertTrue(prompt.contains("refusal is not permission to bypass it with shell `git worktree add`"), context)
                    XCTAssertTrue(prompt.contains("do not retry the refused mutation through another execution surface"), context)

                    if role == .explore {
                        XCTAssertTrue(prompt.contains("do not create worktrees or checkouts by any means"), context)
                        XCTAssertFalse(prompt.contains("manage_worktree"), context)
                        XCTAssertFalse(prompt.contains("agent_run"), context)
                        XCTAssertFalse(prompt.contains("oracle_export_path"), context)
                    } else {
                        XCTAssertTrue(AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(toolName: "manage_worktree", taskLabelKind: role), context)
                        XCTAssertTrue(prompt.contains("omit `path` to use the app-managed `.repoprompt-worktrees` container"), context)
                        XCTAssertTrue(prompt.contains("omit `worktree_path`"), context)
                        XCTAssertTrue(prompt.contains("only for a user-requested location"), context)
                        if provider == .codexExec {
                            XCTAssertTrue(prompt.contains("`mcp__RepoPromptCE__manage_worktree`"), context)
                            XCTAssertFalse(prompt.contains("`mcp__RepoPrompt__manage_worktree`"), context)
                            XCTAssertFalse(prompt.contains("`manage_worktree`"), context)
                        } else {
                            XCTAssertTrue(prompt.contains("`manage_worktree`"), context)
                        }
                    }
                }
            }
        }
    }

    func testDefaultCreationUsesRepositorySiblingRatherThanSystemTemporaryDirectory() throws {
        // A persistent synthetic root avoids making a temporary test fixture look like
        // evidence that production defaults are temporary. Planning creates no files.
        let repository = URL(fileURLWithPath: "/Users/worktree-policy-fixture/projects/repo", isDirectory: true)
        let container = "/Users/worktree-policy-fixture/projects/.repoprompt-worktrees/repo"
        let purposes: [GitWorktreeDefaultPathPlanner.Purpose] = [
            .standaloneCreate(now: Date(timeIntervalSince1970: 0)),
            .agentStart(sessionID: "placement-policy")
        ]
        for purpose in purposes {
            let plan = try GitWorktreeDefaultPathPlanner.plan(.init(mainWorktreeRoot: repository, purpose: purpose))
            XCTAssertEqual(plan.appManagedContainer.path, container)
            XCTAssertTrue(plan.path.path.hasPrefix(container + "/"))
            XCTAssertFalse(plan.createRequest.allowExternalPath)
        }
    }

    func testOracleLogPagingVisibilityFollowsExploreHidingDisabledStateAndRouteProjection() throws {
        // Explore role hides oracle_chat_log
        XCTAssertFalse(
            AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                toolName: MCPWindowToolName.oracleChatLog,
                taskLabelKind: .explore
            )
        )
        XCTAssertTrue(
            AgentModeMCPToolAdvertisementPolicy.shouldAdvertise(
                toolName: MCPWindowToolName.oracleChatLog,
                taskLabelKind: .pair
            )
        )

        let canonical = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definitions.first(where: { $0.name == MCPWindowToolName.oracleChatLog }))

        // Route projection omitting `page` strips `page` from projected schema
        let noPageRoute = MCPRouteToolSupport.restricted(
            supportedToolNames: [MCPWindowToolName.oracleChatLog],
            projections: [
                MCPWindowToolName.oracleChatLog: .init(
                    operations: ["read"],
                    allowedParameters: ["op", "chat_id", "limit", "include_user"]
                )
            ]
        )
        let projectedNoPage = noPageRoute.project(canonical)
        XCTAssertNil(projectedNoPage.inputSchema.objectValue?["properties"]?.objectValue?["page"])

        // Route projection allowing only `read` + `page` keeps `page` and restricts `op` enum to `read`
        let readOnlyRoute = MCPRouteToolSupport.restricted(
            supportedToolNames: [MCPWindowToolName.oracleChatLog],
            projections: [
                MCPWindowToolName.oracleChatLog: .init(
                    operations: ["read"],
                    allowedParameters: ["op", "chat_id", "limit", "include_user", "page"]
                )
            ]
        )
        let projectedReadOnly = readOnlyRoute.project(canonical)
        XCTAssertNotNil(projectedReadOnly.inputSchema.objectValue?["properties"]?.objectValue?["page"])
        let opEnum = projectedReadOnly.inputSchema.objectValue?["properties"]?.objectValue?["op"]?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue)
        XCTAssertEqual(opEnum, ["read"])

        // Action filtering strips disallowed ops while keeping allowed ops and unrelated payload fields
        let payload: Value = .object([
            "chat_id": .string("c1"),
            "response": .string("body"),
            "actions": .array([
                .object(["row": .int(0), "next_action": .object(["tool": .string("oracle_chat_log"), "arguments": .object(["op": .string("read")])])]),
                .object(["row": .int(1), "next_action": .object(["tool": .string("oracle_chat_log"), "arguments": .object(["op": .string("collect")])])])
            ])
        ])
        let readOnlyFiltered = OracleLogPage.filterActions(in: payload, allowOperation: { $0 == "read" })
        XCTAssertEqual(readOnlyFiltered.objectValue?["actions"]?.arrayValue?.count, 1)
        XCTAssertEqual(readOnlyFiltered.objectValue?["response"]?.stringValue, "body")
        let stripped = OracleLogPage.stripActions(from: payload)
        XCTAssertNil(stripped.objectValue?["actions"])
        XCTAssertEqual(stripped.objectValue?["response"]?.stringValue, "body")
    }
}
