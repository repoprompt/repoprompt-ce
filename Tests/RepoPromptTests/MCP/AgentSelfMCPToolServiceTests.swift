import Foundation
import MCP
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentSelfMCPToolServiceTests: XCTestCase {
    func testWakeResultCardShowsOnlyChangedFields() throws {
        let card = try XCTUnwrap(AgentToolCardRenderSummaryBuilder.build(
            normalizedToolName: "self_configure_wake", statusWord: "success",
            rawObject: ["changed": ["routine_interval_seconds": 0, "keep_alive_enabled": true]],
            argsObject: ["auto_wake_on_updates": false]
        ))
        XCTAssertEqual(card.title, "self_configure_wake")
        XCTAssertEqual(card.subtitle, "Routine wake delay: No delay • Keep-alive: On")
    }

    func testWakePatchRejectsSelectorsWrappersAndUnsupportedValues() {
        let patch: [String: Value] = ["keep_alive_enabled": .bool(true)]
        for invalid: [String: Value] in [
            [:], ["args": .object(patch), "extra": .bool(true)],
            patch.merging(["_windowID": .int(1)]) { _, new in new },
            patch.merging(["context_id": .string("elsewhere")]) { _, new in new },
            ["keep_alive_interval_seconds": .int(601)], ["routine_interval_seconds": .double(60)],
            ["auto_wake_on_updates": .null]
        ] {
            XCTAssertNil(AgentSelfMCPToolService.parseWakePatch(invalid), "\(invalid)")
        }
        for seconds in AgentSessionLinkPeriodicWakeInterval.optionsSeconds {
            XCTAssertNotNil(AgentSelfMCPToolService.parseWakePatch(["keep_alive_interval_seconds": .int(seconds)]))
        }
        for seconds in [0] + AgentSessionLinkRoutineWakeInterval.optionsSeconds {
            XCTAssertNotNil(AgentSelfMCPToolService.parseWakePatch(["routine_interval_seconds": .int(seconds)]))
        }
    }

    func testTopLevelCallerCanPatchKeepAliveButNotMixInAutoWake() async throws {
        let fixture = Fixture()
        let vm = fixture.window.agentModeViewModel
        let tabID = UUID()
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: tabID, name: "Self wake")
        defer { withExtendedLifetime(workspace) {} }
        let session = vm.session(for: tabID)
        session.hasLoadedPersistedState = true
        let runID = UUID()
        session.installRunID(runID)
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let attempt = session.beginRunAttempt(source: "test.self-wake")
        session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: tabID)
        fixture.origin = .init(endpoint: endpoint, runID: runID, runAttemptID: attempt.attemptID, wakeAdmission: .init(session: session))
        fixture.resolvedEndpoint = endpoint
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: folder.appendingPathComponent("settings.json")))
        let service = fixture.makeService()
        let patch: [String: Value] = ["keep_alive_enabled": .bool(true), "keep_alive_interval_seconds": .int(7200)]
        let off = try await service.configureWake(args: patch, settings: settings)
        XCTAssertEqual(off.objectValue?["result"], .string("not_allowed"))
        settings.setAutomaticWakesPaused(true)
        settings.setAllowsSelfWakeConfiguration(true)
        let mixed = try await service.configureWake(args: patch.merging(["routine_interval_seconds": .int(0)]) { _, new in new }, settings: settings)
        XCTAssertEqual(mixed, off)
        XCTAssertFalse(session.oversight.periodicIdleWakeEnabled)
        session.parentSessionID = UUID()
        let child = try await service.configureWake(args: patch, settings: settings)
        XCTAssertEqual(child, off)
        session.parentSessionID = nil
        let allowed = try await service.configureWake(args: patch, settings: settings)
        XCTAssertEqual(allowed.objectValue?["changed"], .object(patch))
        XCTAssertEqual(allowed.objectValue?["persistence"], .string("requested"))
        XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
        XCTAssertTrue(session.oversight.periodicIdleWakeAllowsStandalone)
        XCTAssertEqual(session.oversight.periodicIdleWakeIntervalSeconds, 7200)
        XCTAssertTrue(settings.automaticWakesPaused())
        let noop = try await service.configureWake(args: patch, settings: settings)
        XCTAssertEqual(noop.objectValue?["changed"], .object([:]))
        XCTAssertNil(noop.objectValue?["persistence"])
        fixture.wakeRouteCurrent = false
        let disconnected = try await service.configureWake(args: ["keep_alive_enabled": .bool(false)], settings: settings)
        XCTAssertEqual(disconnected, off)
        fixture.wakeRouteCurrent = true
        fixture.origin = .init(endpoint: endpoint, runID: runID, runAttemptID: UUID(), wakeAdmission: .init(session: session))
        let stale = try await service.configureWake(args: ["keep_alive_enabled": .bool(false)], settings: settings)
        XCTAssertEqual(stale, off)
        XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
        #if DEBUG
            fixture.origin = .init(endpoint: endpoint, runID: runID, runAttemptID: attempt.attemptID, wakeAdmission: .init(session: session))
            let authority = DomainAgentSessionLinkAuthority(identity: .init(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let target = DomainAgentSessionLinkEndpointIdentity(
                windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            guard case let .reserved(reservation, _) = await authority.reserveLink(
                observer: endpoint, target: target, capabilities: DomainAgentSessionLinkCapability.managed
            ), case let .activated(activated) = await authority.activateLink(
                reservation: reservation,
                initialSnapshot: .init(
                    sessionID: target.sessionID, displayName: "Target", providerDisplayName: "Fake", status: .idle,
                    board: .empty, idleForSend: true, pendingInteractionKind: nil,
                    latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date()
                ),
                sourcePublicationSequence: 1
            ) else { return XCTFail("Expected one live outbound grant") }
            var revokingService = service
            var reachedBoundary = false
            revokingService.testBeforeWakeMutation = {
                reachedBoundary = true
                _ = await authority.revoke(linkID: activated.grant.id, generation: activated.grant.generation, reason: .userRequested)
            }
            let oldAutoWake = session.oversight.autoWakeOnUpdates
            let revoked = try await revokingService.configureWake(args: [
                "auto_wake_on_updates": .bool(!oldAutoWake), "keep_alive_enabled": .bool(false)
            ], settings: settings, authority: authority)
            XCTAssertTrue(reachedBoundary)
            XCTAssertEqual(revoked, off)
            XCTAssertEqual(session.oversight.autoWakeOnUpdates, oldAutoWake)
            XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)

            var optingOut = service
            optingOut.testBeforeWakeMutation = { settings.setAllowsSelfWakeConfiguration(false) }
            let afterOptOut = try await optingOut.configureWake(args: ["keep_alive_enabled": .bool(false)], settings: settings)
            XCTAssertEqual(afterOptOut, off)
            XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
            settings.setAllowsSelfWakeConfiguration(true)

            // Claiming Stop and finishing cleanup are separate turns. Neither the
            // outstanding claim nor its later release can revive this tool call.
            let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
            let stopID = UUID()
            var stoppedService = service
            stoppedService.testBeforeWakeMutation = {
                XCTAssertTrue(session.stopState.claimManagedStop(id: stopID, binding: binding))
            }
            let disable: [String: Value] = ["keep_alive_enabled": .bool(false)]
            let duringStop = try await stoppedService.configureWake(args: disable, settings: settings)
            XCTAssertEqual(duringStop, off)
            XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
            session.stopState.invalidateScheduledStarts()
            XCTAssertTrue(session.stopState.releaseManagedStop(id: stopID, binding: binding))
            let afterStop = try await service.configureWake(args: disable, settings: settings)
            XCTAssertEqual(afterStop, off)
            XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
        #endif
    }

    func testAttachedWindowProductionResolverAppliesOutboundFencedAutoWakeAndKeepAlive() async throws {
        #if DEBUG
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AttachedWindowSelfWake-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let domain = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "attached-self-wake-\(UUID())", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            try await domain.start()
            addTeardownBlock {
                _ = await domain.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }

            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(domain) {
                let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
                GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
                let window = WindowState()
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
                WindowStatesManager.shared.registerWindowState(window)
                let manager = ServerNetworkManager.shared
                let clientName = "attached-self-wake-\(UUID().uuidString)"
                let connectionID = UUID()
                let runID = UUID()
                let tabID = UUID()
                let previousSelfWake = GlobalSettingsStore.shared.scalarPreferences.agentMode?.allowsSelfWakeConfiguration
                var activatedGrant: DomainAgentSessionLinkGrant?

                @MainActor
                func tearDownFixture() async {
                    GlobalSettingsStore.shared.updateAgentModeScalar(commit: false) { $0.allowsSelfWakeConfiguration = previousSelfWake }
                    if let activatedGrant {
                        _ = await AgentSessionLinkRuntimeBridge.sharedLinkAuthority.revoke(
                            linkID: activatedGrant.id, generation: activatedGrant.generation, reason: .userRequested
                        )
                    }
                    await manager.clearClientConnectionPolicy(for: clientName, windowID: window.windowID, runID: runID)
                    await manager.removeConnection(connectionID)
                    await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
                    await manager.stop()
                    await window.tearDown()
                    WindowStatesManager.shared.unregisterWindowState(window)
                }

                do {
                    await window.workspaceManager.awaitInitialized()
                    let workspace = window.workspaceManager.createWorkspace(
                        name: "Attached self wake \(UUID().uuidString.prefix(8))",
                        repoPaths: [],
                        ephemeral: true
                    )
                    let switchResult = await window.workspaceManager.switchWorkspace(
                        to: workspace,
                        saveState: false,
                        reason: "attachedSelfWakeInitial"
                    )
                    XCTAssertEqual(switchResult, .switched)
                    let workspaceIndex = try XCTUnwrap(
                        window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id }
                    )
                    window.workspaceManager.workspaces[workspaceIndex].composeTabs = [
                        ComposeTabState(id: tabID, name: "Attached self wake")
                    ]
                    window.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = tabID
                    let reloadResult = await window.workspaceManager.reactivateWorkspaceAfterReplacement(
                        window.workspaceManager.workspaces[workspaceIndex],
                        reason: "attachedSelfWakeTab"
                    )
                    XCTAssertEqual(reloadResult, .switched)
                    let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)

                    let vm = window.agentModeViewModel
                    let session = vm.session(for: tabID)
                    session.hasLoadedPersistedState = true
                    session.oversight.autoWakeOnUpdates = false
                    session.oversight.routineWakeIntervalEnabled = false
                    session.installRunID(runID)
                    _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true))
                    session.recordRestorationAuthoritative(.persistedPayloadApplied)
                    let attempt = session.beginRunAttempt(source: "test.attached-self-wake")
                    session.runState = .running
                    let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: tabID)
                    XCTAssertNil(AgentSessionLinkRuntimeBridge.shared.overseerBootstrapState(for: endpoint)?.activation)

                    let target = DomainAgentSessionLinkEndpointIdentity(
                        windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: UUID(), sessionID: UUID(),
                        persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
                    )
                    let sharedAuthority = AgentSessionLinkRuntimeBridge.sharedLinkAuthority
                    guard case let .reserved(reservation, _) = await sharedAuthority.reserveLink(
                        observer: endpoint, target: target, capabilities: DomainAgentSessionLinkCapability.managed
                    ), case let .activated(activated) = await sharedAuthority.activateLink(
                        reservation: reservation,
                        initialSnapshot: .init(
                            sessionID: target.sessionID, displayName: "Target", providerDisplayName: "Fake", status: .idle,
                            board: .empty, idleForSend: true, pendingInteractionKind: nil,
                            latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date()
                        ),
                        sourcePublicationSequence: 1
                    ) else {
                        await tearDownFixture()
                        return XCTFail("Expected live outbound grant on shared authority")
                    }
                    activatedGrant = activated.grant

                    let receipt = await manager.installClientConnectionPolicy(
                        for: clientName,
                        windowID: window.windowID,
                        restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                        oneShot: true,
                        reason: "Attached window self-wake test",
                        ttl: 15,
                        tabID: tabID,
                        runID: runID,
                        additionalTools: nil,
                        purpose: .agentModeRun,
                        taskLabelKind: nil,
                        allowsAgentExternalControlTools: false,
                        requiresExpectedAgentPID: false
                    )
                    XCTAssertNotNil(receipt)
                    await manager.debugInstallDirectAdmissionConnectionForTesting(
                        connectionID: connectionID,
                        connection: TestMCPServerConnection(),
                        pendingClientID: clientName
                    )
                    let applied = await manager.debugApplyPendingPolicy(
                        clientName: clientName,
                        connectionID: connectionID,
                        clientPid: Int(getpid()),
                        bootstrapClientName: "repoprompt_ce_cli_debug",
                        sessionKey: "attached-self-wake-\(runID.uuidString)",
                        pidGateTimeout: 0.25,
                        requireRunRouting: true
                    )
                    XCTAssertEqual(applied.outcome, "applied")
                    XCTAssertEqual(applied.runID, runID)

                    GlobalSettingsStore.shared.updateAgentModeScalar(commit: false) { $0.allowsSelfWakeConfiguration = true }
                    let service = window.mcpServer.agentSelfToolService(route: window.mcpServer.routeResources)
                    let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: attempt.attemptID, wakeAdmission: .init(session: session))
                    let invocation = ToolInvocationContext(
                        origin: .network, invocationID: UUID(), requestID: nil, toolName: MCPWindowToolName.selfConfigureWake,
                        metadata: .init(connectionID: connectionID, clientName: clientName, windowID: window.windowID),
                        dispatchAuthorization: nil
                    )

                    // Positive outbound-fenced Auto-wake patch through production resolveWakeRoute + resolveLinkAuthority
                    // (without bootstrap activation).
                    let autoWakePatch: [String: Value] = [
                        "auto_wake_on_updates": .bool(true), "routine_interval_seconds": .int(300)
                    ]
                    let autoWakeResult: Value = try await MCPInvocationContextBridge.withInvocation(invocation) {
                        try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                            try await service.configureWake(args: autoWakePatch)
                        }
                    }
                    XCTAssertEqual(autoWakeResult.objectValue?["result"], .string("applied"))
                    XCTAssertEqual(autoWakeResult.objectValue?["changed"], .object(autoWakePatch))
                    XCTAssertEqual(autoWakeResult.objectValue?["persistence"], .string("requested"))
                    XCTAssertTrue(session.oversight.autoWakeOnUpdates)
                    XCTAssertTrue(session.oversight.routineWakeIntervalEnabled)
                    XCTAssertEqual(session.oversight.routineWakeIntervalSeconds, 300)

                    // The user activates the same endpoint after removing the grant
                    // sampled by a pending request. Only a fresh call may use it.
                    let activation = AgentSessionOverseerActivation(endpoint: endpoint, token: UUID())
                    var revokingService = service
                    revokingService.testBeforeWakeMutation = {
                        _ = await sharedAuthority.revoke(
                            linkID: activated.grant.id, generation: activated.grant.generation, reason: .userRequested
                        )
                        session.oversight.overseerActivation = activation
                    }
                    let originalKeepAlive = session.oversight.periodicIdleWakeEnabled
                    let stale: Value = try await MCPInvocationContextBridge.withInvocation(invocation) {
                        try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                            try await revokingService.configureWake(args: [
                                "auto_wake_on_updates": .bool(false), "keep_alive_enabled": .bool(!originalKeepAlive)
                            ])
                        }
                    }
                    XCTAssertEqual(AgentSessionLinkRuntimeBridge.shared.overseerBootstrapState(for: endpoint)?.activation, activation)
                    XCTAssertEqual(stale.objectValue?["result"], .string("not_allowed"))
                    XCTAssertTrue(session.oversight.autoWakeOnUpdates)
                    XCTAssertEqual(session.oversight.periodicIdleWakeEnabled, originalKeepAlive)
                    session.oversight.overseerActivation = nil
                    activatedGrant = nil
                    let deniedAutoWake: Value = try await MCPInvocationContextBridge.withInvocation(invocation) {
                        try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                            try await service.configureWake(args: ["auto_wake_on_updates": .bool(false)])
                        }
                    }
                    XCTAssertEqual(deniedAutoWake.objectValue?["result"], .string("not_allowed"))
                    XCTAssertTrue(session.oversight.autoWakeOnUpdates)

                    let keepAliveResult: Value = try await MCPInvocationContextBridge.withInvocation(invocation) {
                        try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                            try await service.configureWake(args: ["keep_alive_enabled": .bool(true)])
                        }
                    }
                    XCTAssertEqual(keepAliveResult.objectValue?["result"], .string("applied"))
                    XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
                    XCTAssertTrue(session.oversight.periodicIdleWakeAllowsStandalone)
                } catch {
                    await tearDownFixture()
                    throw error
                }
                await tearDownFixture()
            }
        #else
            throw XCTSkip("Requires DEBUG MCP routing fixtures.")
        #endif
    }

    func testIndependentHostSelfConfigureWakeAppliesAndEnforcesActivationAndRouteTokenGates() async throws {
        #if DEBUG
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("IndependentSelfWake-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let domain = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "independent-self-wake-\(UUID())", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            try await domain.start()
            addTeardownBlock {
                _ = await domain.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }

            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(domain) {
                let routeIdentity = MCPRouteIdentityAllocator.allocateHost()
                let route = MCPHostRouteResources(identity: routeIdentity, coordinator: domain.routingCoordinator, runtime: domain)
                let codex = CodexAgentModeCoordinator(
                    windowID: route.identity.routeID, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
                    codexControllerFactory: { _, _, _, _, _, _, _, _, _ in preconditionFailure("Self wake test must not start Codex") },
                    connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                    shouldManageCodexTooling: false, codexHookApprovalSettings: GlobalSettingsStore.shared
                )
                let host = AgentSessionRuntimeHost(
                    route: route, codexCoordinator: codex,
                    claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in directory.path }),
                    providerResources: .live(), runRoutingCleaner: { _, _, _ in }, runToolCanceller: { _, _ in 0 }
                )

                let sessionID = UUID()
                var tab = ComposeTabState()
                tab.activeAgentSessionID = sessionID
                var workspace = WorkspaceModel(name: "Independent self wake", repoPaths: [], customStoragePath: directory.appendingPathComponent("saved"))
                workspace.composeTabs = [tab]
                let authority = DomainWorkspaceAuthorityClient(store: domain.workspaceStore, windowID: host.routeID)
                let workspaceFileURL = domain.configuration.workspaceStorageDirectory.appendingPathComponent("\(workspace.id.uuidString).json")
                let created = try await authority.create(workspace, fileURL: workspaceFileURL)
                XCTAssertTrue(created.disposition == .applied || created.disposition == .unchanged || created.disposition == .deduplicated)

                let files = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
                let keys = KeyManager()
                let apiSettings = APISettingsViewModel(
                    aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false
                )
                let settingsLease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: apiSettings))
                let activations = AgentWorkspaceSessionIndexStore()
                activations.receiveWorkspaceSwitchNotification(workspace)
                let activation = try AgentSessionHostWorkspaceActivation(
                    windowID: host.routeID, authority: authority, activations: activations,
                    resources: .init(files: files, contexts: domain.contextStore), settings: settingsLease
                )

                let manager = ServerNetworkManager.shared
                let clientName = "independent-self-wake-\(UUID().uuidString)"
                let connectionID = UUID()
                let runID = UUID()
                var installedReceipt: MCPRunRoutingCleanupReceipt?
                let previousSelfWake = GlobalSettingsStore.shared.scalarPreferences.agentMode?.allowsSelfWakeConfiguration

                @MainActor
                func tearDownFixture() async {
                    GlobalSettingsStore.shared.updateAgentModeScalar(commit: false) { $0.allowsSelfWakeConfiguration = previousSelfWake }
                    await manager.clearClientConnectionPolicy(for: clientName, windowID: host.routeID, runID: runID)
                    await manager.removeConnection(connectionID)
                    if let installedReceipt {
                        await manager.cleanupRunRoutingState(ownedBy: installedReceipt)
                    }
                    await manager.cleanupRunRoutingState(for: runID, windowID: host.routeID)
                    await manager.stop()
                    await activation.release()
                    settingsLease.release()
                    host.scope.replaceSessions([:])
                    if !host.scope.hasReleasedWriterClaims {
                        let drain = host.beginRetirement(adapters: .init(
                            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                            captureProvider: { _ in throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                        ))
                        drain.attemptRecovery()
                        _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    }
                    await host.route.close()
                }

                do {
                    try await host.installWorkspaceActivation(
                        activation, attachmentWorkspaceDirectory: directory, suppressesAttachmentPersistence: false
                    )
                    try await activation.retainHostFileResources(rootIDs: [])
                    try host.installCanonicalLinkExecution(
                        skillCatalog: AgentSkillCatalog(), perfRecorder: NoopAgentModePerfRecorder(),
                        diagnostics: NoopAgentSessionLinkCatalogEventSink()
                    )
                    let session = host.scope.makeSession(tabID: tab.id)
                    session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: sessionID, workspaceID: workspace.id))
                    session.recordRestorationAuthoritative(.persistedPayloadApplied)
                    session.hasLoadedPersistedState = true
                    session.installRunID(runID)
                    let attempt = session.beginRunAttempt(source: "test.independent-self-wake")
                    session.runState = .running
                    host.scope.replaceSessions([tab.id: session])
                    host.scope.retainExecutableHost()
                    try await host.registerHostCatalog(service: AppGlobalMCPServiceComposition.transport)

                    let links = try XCTUnwrap(host.scope.linkExecution)
                    let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: tab.id))
                    route.installModelEndpointResolver { [weak host] requestedTabID in
                        guard let host, let session = host.scope.sessions[requestedTabID],
                              let command = try? host.scope.admit(session: session),
                              let endpoint = host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: requestedTabID)
                        else { return nil }
                        return .init(endpoint: endpoint, writer: command.identity)
                    }

                    GlobalSettingsStore.shared.updateAgentModeScalar(commit: false) { $0.allowsSelfWakeConfiguration = true }

                    let receipt = await manager.installClientConnectionPolicy(
                        for: clientName,
                        windowID: host.routeID,
                        restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                        oneShot: true,
                        reason: "Independent self-wake test",
                        ttl: 15,
                        tabID: tab.id,
                        runID: runID,
                        additionalTools: nil,
                        purpose: .agentModeRun,
                        taskLabelKind: nil,
                        allowsAgentExternalControlTools: false,
                        requiresExpectedAgentPID: false,
                        routingOwner: host.route,
                        originatingContextSource: host.originatingContextSource
                    )
                    installedReceipt = receipt
                    XCTAssertNotNil(receipt)
                    await manager.debugInstallDirectAdmissionConnectionForTesting(
                        connectionID: connectionID,
                        connection: TestMCPServerConnection(),
                        pendingClientID: clientName
                    )
                    let applied = await manager.debugApplyPendingPolicy(
                        clientName: clientName,
                        connectionID: connectionID,
                        clientPid: Int(getpid()),
                        bootstrapClientName: "repoprompt_ce_cli_debug",
                        sessionKey: "independent-self-wake-\(runID.uuidString)",
                        pidGateTimeout: 0.25,
                        requireRunRouting: true
                    )
                    XCTAssertEqual(applied.outcome, "applied")
                    XCTAssertEqual(applied.runID, runID)
                    let routeToken = await manager.authoritativeRunCatalogRouteToken(
                        runID: runID, windowID: host.routeID, tabID: tab.id
                    )
                    XCTAssertNotNil(routeToken)

                    // 1. Catalog lookup resolves the independent host's session, grants top-level self_configure_wake,
                    //    and rejects a sub-agent.
                    XCTAssertTrue(WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCatalogSession(for: endpoint) === session)
                    let topLevelSnapshot = await manager.liveSessionLinkGrantSnapshot(connectionID: connectionID)
                    let topLevelGrants = try XCTUnwrap(topLevelSnapshot)
                    XCTAssertTrue(topLevelGrants.canConfigureOwnWake)
                    XCTAssertTrue(topLevelGrants.additionalGrants.contains(MCPWindowToolName.selfConfigureWake))

                    session.parentSessionID = UUID()
                    let subagentSnapshot = await manager.liveSessionLinkGrantSnapshot(connectionID: connectionID)
                    let subagentGrants = try XCTUnwrap(subagentSnapshot)
                    XCTAssertFalse(subagentGrants.canConfigureOwnWake)
                    XCTAssertFalse(subagentGrants.additionalGrants.contains(MCPWindowToolName.selfConfigureWake))
                    session.parentSessionID = nil

                    // 2. Top-level Keep-alive change through the live independent host and current catalog route token succeeds.
                    let origin = AgentSelfMCPCallOrigin(endpoint: endpoint, runID: runID, runAttemptID: attempt.attemptID, wakeAdmission: .init(session: session))
                    let liveInvocation = ToolInvocationContext(
                        origin: .network, invocationID: UUID(), requestID: nil, toolName: MCPWindowToolName.selfConfigureWake,
                        metadata: .init(connectionID: connectionID, clientName: clientName, windowID: host.routeID),
                        dispatchAuthorization: nil
                    )
                    let patch: [String: Value] = ["keep_alive_enabled": .bool(true), "keep_alive_interval_seconds": .int(7200)]
                    let okResult: Value = try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                        try await host.executeHostSelfConfigureWake(patch, invocation: liveInvocation)
                    }
                    XCTAssertEqual(okResult.objectValue?["result"], .string("applied"))
                    XCTAssertEqual(okResult.objectValue?["changed"], .object(patch))
                    XCTAssertEqual(okResult.objectValue?["persistence"], .string("requested"))
                    XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
                    XCTAssertTrue(session.oversight.periodicIdleWakeAllowsStandalone)
                    XCTAssertEqual(session.oversight.periodicIdleWakeIntervalSeconds, 7200)

                    // 3. Stale route token (mismatched connection ID) is denied.
                    let staleInvocation = ToolInvocationContext(
                        origin: .network, invocationID: UUID(), requestID: nil, toolName: MCPWindowToolName.selfConfigureWake,
                        metadata: .init(connectionID: UUID(), clientName: clientName, windowID: host.routeID),
                        dispatchAuthorization: nil
                    )
                    let staleResult: Value = try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                        try await host.executeHostSelfConfigureWake(["keep_alive_enabled": .bool(false)], invocation: staleInvocation)
                    }
                    XCTAssertEqual(staleResult.objectValue?["result"], .string("not_allowed"))
                    XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)

                    // 4. Invalidated workspaceActivation is denied and drops catalog session lookup.
                    await activation.release()
                    XCTAssertNil(WindowStatesManager.shared.sessionLinkHost.agentSessionLinkCatalogSession(for: endpoint))
                    let invalidatedResult: Value = try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
                        try await host.executeHostSelfConfigureWake(["keep_alive_enabled": .bool(false)], invocation: liveInvocation)
                    }
                    XCTAssertEqual(invalidatedResult.objectValue?["result"], .string("not_allowed"))
                    XCTAssertTrue(session.oversight.periodicIdleWakeEnabled)
                } catch {
                    await tearDownFixture()
                    throw error
                }
                await tearDownFixture()
            }
        #else
            throw XCTSkip("Requires DEBUG MCP routing fixtures.")
        #endif
    }

    func testRenamedToolDispatchesContextToCallingSession() async throws {
        let fixture = Fixture()
        let registry = MCPDomainToolRegistry()
        let definition = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: "self_compact"))
        let scope = MCPDomainToolRegistrationScope.window(id: fixture.window.windowID)
        try await registry.register(registrationID: .init(), scope: scope, bindings: [
            MCPDomainToolBinding(definition: definition) { args in
                try await .object(fixture.execute(args))
            }
        ])
        let candidate = await registry.resolve(toolName: ServerNetworkManager.canonicalToolName(for: "self_compact"), scope: scope)
        let tool = try XCTUnwrap(candidate)
        let result = try await tool.binding(["op": .string("context")])
        XCTAssertEqual(result.objectValue?["result"], .string("ok"))
        XCTAssertEqual(fixture.reads, 1)
        let legacy = await registry.resolve(toolName: ServerNetworkManager.canonicalToolName(for: "agent_self"), scope: scope)
        XCTAssertNil(legacy)
    }

    func testRenamedToolKeepsSavedAvailability() async throws {
        let suite = "self-compact-availability-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for saved in [["read_file"], ["agent_self", "read_file"], ["self_compact", "read_file"], ["agent_self", "self_compact", "read_file"]] {
            defaults.set(saved, forKey: "mcp.disabledTools")
            let store = ToolAvailabilityStore(defaults: defaults)
            let wasEnabled = saved == ["read_file"]
            XCTAssertEqual(store.isEnabled("self_compact"), wasEnabled)
            XCTAssertEqual(ToolAvailabilityStore(defaults: defaults).isEnabled("self_compact"), wasEnabled)
            XCTAssertFalse(store.disabledTools.contains("agent_self"))
            XCTAssertEqual(
                Set(defaults.stringArray(forKey: "mcp.disabledTools") ?? []),
                wasEnabled ? ["read_file"] : ["self_compact", "read_file"]
            )
            await store.toggle("self_compact", enabled: !wasEnabled)
            XCTAssertEqual(ToolAvailabilityStore(defaults: defaults).isEnabled("self_compact"), !wasEnabled)
            XCTAssertEqual(store.isEnabled("read_file"), false)
        }
    }

    func testDisabledSelfToolCannotReadOrSchedule() async {
        let fixture = Fixture()
        fixture.enabled = false
        for args: [String: Value] in [
            ["op": .string("context")],
            ["op": .string("compact"), "note": .string("continue"), "idempotency_key": .string("key")]
        ] {
            do {
                _ = try await fixture.execute(args)
                XCTFail("Disabled self_compact must not enter the calling session")
            } catch let error as MCPError {
                XCTAssertEqual(error, .invalidParams("self_compact is disabled."))
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(fixture.reads, 0)
        XCTAssertEqual(fixture.schedules, 0)
    }

    func testContextReturnsExactLoadAndStatusOrNull() async throws {
        let fixture = Fixture()
        let load = try XCTUnwrap(DomainAgentSessionContextLoad(
            usedTokens: 123, windowTokens: 1000, confidence: .exact
        ))
        fixture.snapshot = .init(context: load, selfCompact: nil)
        let result = try await fixture.execute(["op": .string("context")])
        XCTAssertEqual(result["result"], .string("ok"))
        XCTAssertEqual(result["context"]?.objectValue?["used_tokens"], .int(123))
        XCTAssertEqual(result["context"]?.objectValue?["window_tokens"], .int(1000))
        XCTAssertEqual(result["context"]?.objectValue?["used_percent"], .double(12.3))
        XCTAssertEqual(result["context"]?.objectValue?["confidence"], .string("exact"))
        XCTAssertEqual(result["self_compact"], .null)

        fixture.snapshot = .init(context: nil, selfCompact: nil)
        let unknown = try await fixture.execute(["op": .string("context")])
        XCTAssertEqual(unknown["context"], .null)
    }

    func testCompactSchedulesOnceAndSameKeyOnlyReplaysIdenticalNote() async throws {
        let fixture = Fixture()
        let args: [String: Value] = [
            "op": .string("compact"), "note": .string("continue\n  verbatim"),
            "idempotency_key": .string("request-1")
        ]
        let first = try await fixture.execute(args)
        XCTAssertEqual(first["result"], .string("scheduled"))
        XCTAssertEqual(first["duplicate"], .bool(false))
        XCTAssertEqual(first["note_bytes"], .int("continue\n  verbatim".utf8.count))
        XCTAssertTrue(first["guidance"]?.stringValue?.contains("finish this turn normally") == true)
        XCTAssertEqual(fixture.schedules, 1)
        let repeatResult = try await fixture.execute(args)
        XCTAssertEqual(repeatResult["request_id"], first["request_id"])
        XCTAssertEqual(repeatResult["duplicate"], .bool(true))
        XCTAssertTrue(repeatResult["detail"]?.stringValue?.contains("no new compaction") == true)
        XCTAssertEqual(fixture.schedules, 1)
        let conflict = try await fixture.execute(args.merging(["note": .string("different")]) { _, new in new })
        XCTAssertEqual(conflict["reason"], .string("idempotency_conflict"))
        XCTAssertTrue(conflict["detail"]?.stringValue?.contains("latest settlement") == true)
        let pending = try await fixture.execute(args.merging(["idempotency_key": .string("request-2")]) { _, new in new })
        XCTAssertEqual(pending["reason"], .string("compact_already_pending"))
        XCTAssertTrue(pending["detail"]?.stringValue?.contains("active request") == true)
        XCTAssertEqual(fixture.schedules, 1)
    }

    func testUnsupportedCompactAndUnverifiedParkedStatusHaveJustInTimeGuidance() async throws {
        let fixture = Fixture()
        fixture.forcedAdmission = .blocked(reason: "not_supported")
        let blocked = try await fixture.execute([
            "op": .string("compact"), "note": .string("continue"), "idempotency_key": .string("key")
        ])
        XCTAssertTrue(blocked["detail"]?.stringValue?.contains("/compact") == true)

        fixture.snapshot = .init(context: nil, selfCompact: .init(
            requestID: UUID(), phase: "parked", outcome: .completionUnverified,
            completionVerified: false, noteDelivery: .parked, recoveryNote: "continue"
        ))
        let context = try await fixture.execute(["op": .string("context")])
        let detail = context["self_compact"]?.objectValue?["detail"]?.stringValue
        XCTAssertTrue(detail?.contains("not verified") == true)
        XCTAssertTrue(detail?.contains("next ordinary send") == true)

        fixture.snapshot = .init(context: nil, selfCompact: .init(
            requestID: UUID(), phase: "acpSettling", outcome: nil,
            completionVerified: nil, noteDelivery: nil, recoveryNote: nil
        ))
        let settling = try await fixture.execute(["op": .string("context")])
        XCTAssertTrue(settling["self_compact"]?.objectValue?["detail"]?.stringValue?.contains("may still be running") == true)

        fixture.snapshot = .init(context: nil, selfCompact: .init(
            requestID: UUID(), phase: nil, outcome: .recoveryRequired,
            completionVerified: false, noteDelivery: .deliveryUnknown, recoveryNote: "continue"
        ))
        let recovery = try await fixture.execute(["op": .string("context")])
        let recoveryDetail = recovery["self_compact"]?.objectValue?["detail"]?.stringValue
        XCTAssertTrue(recoveryDetail?.contains("not automatically retried") == true)
        XCTAssertTrue(recoveryDetail?.contains("explicit recovery") == true)
    }

    func testNativeUnverifiedAndPersistenceWarningReasonHaveProviderNeutralGuidance() async throws {
        let fixture = Fixture()
        fixture.snapshot = .init(context: nil, selfCompact: .init(
            requestID: UUID(), phase: nil, outcome: .completionUnverified,
            completionVerified: false, noteDelivery: .notSent, recoveryNote: "continue"
        ))
        let context = try await fixture.execute(["op": .string("context")])
        XCTAssertEqual(
            context["self_compact"]?.objectValue?["detail"],
            .string("Compaction completion is not verified.")
        )

        fixture.forcedAdmission = .blocked(reason: "session_not_exclusive")
        let blocked = try await fixture.execute([
            "op": .string("compact"), "note": .string("continue"), "idempotency_key": .string("key")
        ])
        XCTAssertEqual(blocked["reason"], .string("session_not_exclusive"))
        XCTAssertEqual(
            blocked["detail"],
            .string("Exclusive durable ownership could not be confirmed; compaction is refused.")
        )
    }

    func testNoTargetSelectorOrUnknownOperationCanReachReadOrSchedule() async {
        let fixture = Fixture()
        for key in [
            "session_id", "session_ids", "window_id", "tab_id", "context_id",
            "caller_session_id", "_tabID", "_windowID"
        ] {
            await assertInvalid(fixture, ["op": .string("context"), key: .string(UUID().uuidString)])
            await assertInvalid(fixture, [
                "op": .string("compact"), "note": .string("continue"),
                "idempotency_key": .string("key"), key: .string(UUID().uuidString)
            ])
        }
        await assertInvalid(fixture, ["op": .string("poll")])
        await assertInvalid(fixture, [:])
        XCTAssertEqual(fixture.reads, 0)
        XCTAssertEqual(fixture.schedules, 0)
    }

    func testNoteValidationIsUTF8BoundedAndRejectsMalformedKeysBeforeMutation() async {
        let fixture = Fixture()
        for note in ["", " \t\n", "a\u{0000}b", String(repeating: "😀", count: 16385)] {
            await assertInvalid(fixture, [
                "op": .string("compact"), "note": .string(note),
                "idempotency_key": .string("key")
            ])
        }
        for key: Value in [.null, .string(""), .string(String(repeating: "x", count: 201))] {
            await assertInvalid(fixture, [
                "op": .string("compact"), "note": .string("valid"), "idempotency_key": key
            ])
        }
        XCTAssertEqual(fixture.schedules, 0)
    }

    func testCompactUsesCallingSessionsWindowByteLimit() async throws {
        let fixture = Fixture()
        fixture.snapshot = try .init(context: XCTUnwrap(DomainAgentSessionContextLoad(
            usedTokens: nil, windowTokens: 200_000, confidence: nil
        )), selfCompact: nil)
        let note = String(repeating: "😀", count: 20000)
        let args: [String: Value] = [
            "op": .string("compact"), "note": .string(note), "idempotency_key": .string("limit")
        ]
        let result = try await fixture.execute(args)
        XCTAssertEqual(result["result"], .string("scheduled"))
        XCTAssertEqual(result["note_bytes"], .int(80000))
        XCTAssertEqual(fixture.state.active?.note, note)
        do {
            _ = try await fixture.execute(args.merging(["note": .string(note + "x"), "idempotency_key": .string("new-oversized")]) { _, new in new })
            XCTFail("One byte above the calling session's limit must be refused")
        } catch let error as MCPError {
            XCTAssertEqual(error, .invalidParams("self_compact compact note is 80001 UTF-8 bytes; maximum 80000 for this session (10% of context window at 4 UTF-8 bytes/token)."))
        }
        XCTAssertEqual(fixture.schedules, 1)
    }

    func testCompactUnknownWindowUsesFallbackByteLimit() async throws {
        let usedOnly = try XCTUnwrap(DomainAgentSessionContextLoad(
            usedTokens: 123, windowTokens: nil, confidence: .exact
        ))
        for context in [nil, usedOnly] {
            let fixture = Fixture()
            fixture.snapshot = .init(context: context, selfCompact: nil)
            let note = String(repeating: "x", count: 65536)
            let args: [String: Value] = [
                "op": .string("compact"), "note": .string(note), "idempotency_key": .string("fallback")
            ]
            let result = try await fixture.execute(args)
            XCTAssertEqual(result["result"], .string("scheduled"))
            XCTAssertEqual(result["note_bytes"], .int(65536))
            do {
                _ = try await fixture.execute(args.merging(["note": .string(note + "x"), "idempotency_key": .string("new-oversized")]) { _, new in new })
                XCTFail("One byte above the fallback must be refused")
            } catch let error as MCPError {
                XCTAssertEqual(error, .invalidParams("self_compact compact note is 65537 UTF-8 bytes; maximum 65536 for this session (unknown context window fallback)."))
            }
            XCTAssertEqual(fixture.schedules, 1)
        }
    }

    func testIdenticalRetryDeduplicatesAfterWindowShrinksOrResolvesSmaller() async throws {
        let large = try XCTUnwrap(DomainAgentSessionContextLoad(
            usedTokens: nil, windowTokens: 200_000, confidence: nil
        ))
        let small = try XCTUnwrap(DomainAgentSessionContextLoad(
            usedTokens: nil, windowTokens: 1000, confidence: nil
        ))
        for initialContext in [nil, large] {
            for settled in [false, true] {
                let fixture = Fixture()
                fixture.snapshot = .init(context: initialContext, selfCompact: nil)
                let note = String(repeating: "x", count: 8880)
                let args: [String: Value] = [
                    "op": .string("compact"), "note": .string(note), "idempotency_key": .string("retry")
                ]
                let first = try await fixture.execute(args)
                if settled {
                    fixture.state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
                }
                fixture.snapshot = .init(context: small, selfCompact: fixture.state.status)
                let duplicate = try await fixture.execute(args)
                XCTAssertEqual(duplicate["duplicate"], .bool(true))
                XCTAssertEqual(duplicate["request_id"], first["request_id"])
                XCTAssertEqual(duplicate["result"], .string(settled ? "settled" : "scheduled"))

                let conflict = try await fixture.execute(args.merging(["note": .string(note + "x")]) { _, new in new })
                XCTAssertEqual(conflict["reason"], .string("idempotency_conflict"))
                do {
                    _ = try await fixture.execute(args.merging(["idempotency_key": .string("new")]) { _, new in new })
                    XCTFail("A new oversized request must still be refused")
                } catch let error as MCPError {
                    XCTAssertEqual(error, .invalidParams("self_compact compact note is 8880 UTF-8 bytes; maximum 400 for this session (10% of context window at 4 UTF-8 bytes/token)."))
                }
                XCTAssertEqual(fixture.schedules, 1)
            }
        }
    }

    func testCompactAcceptsPreviouslyRejected8880ByteNote() async throws {
        let fixture = Fixture()
        fixture.snapshot = try .init(context: XCTUnwrap(DomainAgentSessionContextLoad(
            usedTokens: nil, windowTokens: 200_000, confidence: nil
        )), selfCompact: nil)
        let result = try await fixture.execute([
            "op": .string("compact"), "note": .string(String(repeating: "x", count: 8880)),
            "idempotency_key": .string("larger-note")
        ])
        XCTAssertEqual(result["result"], .string("scheduled"))
        XCTAssertEqual(result["note_bytes"], .int(8880))
        XCTAssertEqual(fixture.schedules, 1)
    }

    func testCompactWithoutSelfSnapshotFailsClosed() async {
        let fixture = Fixture()
        fixture.snapshot = nil
        await assertUnavailable(fixture)
        XCTAssertEqual(fixture.schedules, 0)
    }

    func testUnresolvedExternalAndReboundOriginFailClosed() async {
        let fixture = Fixture()
        fixture.origin = nil
        await assertUnavailable(fixture)
        fixture.origin = .init(endpoint: fixture.endpoint, runID: UUID(), runAttemptID: UUID())
        fixture.resolvedEndpoint = .init(
            windowID: fixture.endpoint.windowID, workspaceID: fixture.endpoint.workspaceID,
            tabID: UUID(), sessionID: fixture.endpoint.sessionID,
            persistentBindingGeneration: fixture.endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.endpoint.bindingTransitionGeneration
        )
        await assertUnavailable(fixture)
        fixture.resolvedEndpoint = nil
        await assertUnavailable(fixture)
        XCTAssertEqual(fixture.reads, 0)
        XCTAssertEqual(fixture.schedules, 0)
    }

    private func assertUnavailable(_ fixture: Fixture) async {
        for args: [String: Value] in [
            ["op": .string("context")],
            ["op": .string("compact"), "note": .string("continue"), "idempotency_key": .string("key")]
        ] {
            do {
                _ = try await fixture.execute(args)
                XCTFail("unresolved or changed caller must be denied")
            } catch let error as MCPError {
                XCTAssertEqual("\(error)", "\(AgentSelfMCPToolService.unavailableError)")
            } catch { XCTFail("\(error)") }
        }
    }

    private func assertInvalid(_ fixture: Fixture, _ args: [String: Value]) async {
        do {
            _ = try await fixture.execute(args)
            XCTFail("expected invalid params")
        } catch is MCPError {
            // Every malformed form is denied before mutating a session.
        } catch { XCTFail("\(error)") }
    }

    @MainActor
    private final class Fixture {
        let window = WindowState()
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        var origin: AgentSelfMCPCallOrigin?
        var resolvedEndpoint: DomainAgentSessionLinkEndpointIdentity?
        var snapshot: AgentSelfContextSnapshot? = .init(context: nil, selfCompact: nil)
        var state = AgentSelfCompactState()
        var reads = 0
        var schedules = 0
        var forcedAdmission: AgentSelfMCPToolService.Admission?
        var enabled = true
        var wakeRouteCurrent = true

        init() {
            endpoint = .init(
                windowID: window.windowID, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            origin = .init(endpoint: endpoint, runID: UUID(), runAttemptID: UUID())
            resolvedEndpoint = endpoint
        }

        func makeService() -> AgentSelfMCPToolService {
            AgentSelfMCPToolService(
                captureRequestMetadata: {
                    .init(connectionID: UUID(), clientName: "agent-self-test", windowID: self.window.windowID)
                },
                requireTargetWindow: { self.window },
                resolveObserverEndpoint: { _, _ in self.resolvedEndpoint },
                captureCallOrigin: { self.origin },
                enterNoop: { window, origin, invocationID, argumentsAreEmpty in
                    window.agentModeViewModel.enterSelfNoopBody(
                        origin: origin, invocationID: invocationID, argumentsAreEmpty: argumentsAreEmpty
                    )
                },
                acceptNoop: { window, origin, endpoint, invocationID in
                    window.agentModeViewModel.acceptSelfNoopBody(origin: origin, endpoint: endpoint, invocationID: invocationID)
                },
                readSelf: { _, _, _ in
                    self.reads += 1
                    return self.snapshot
                },
                scheduleCompact: { _, _, _, note, key in
                    if let forcedAdmission = self.forcedAdmission {
                        return forcedAdmission
                    }
                    var state = self.state
                    let limit = AgentSessionSelfCompactNotePolicy.noteLimit(windowTokens: self.snapshot?.context?.windowTokens)
                    let reservation = state.reserve(
                        note: note, idempotencyKey: key,
                        maximumNoteUTF8Bytes: limit.maximumUTF8Bytes
                    )
                    switch reservation {
                    case let .scheduled(attempt):
                        self.schedules += 1
                        self.state = state
                        return .scheduled(attempt)
                    case let .duplicate(id):
                        return .duplicate(requestID: id, status: state.status)
                    case .conflict: return .blocked(reason: "idempotency_conflict")
                    case .alreadyPending: return .blocked(reason: "compact_already_pending")
                    case let .invalidNote(.tooLong(byteCount, maximum)):
                        return .noteTooLong(byteCount: byteCount, maximum: maximum, basis: limit.basis)
                    case .invalidNote, .invalidIdempotencyKey: return .blocked(reason: "invalid")
                    }
                },
                resolveWakeRoute: { _, origin in
                    guard self.resolvedEndpoint == origin.endpoint else { return nil }
                    let vm = self.window.agentModeViewModel
                    let links = vm.linkExecutionRuntime
                    return .init { patch, settings, outbound in
                        await links.agentSelfConfigureWake(
                            patch: patch, origin: origin, settings: settings, outbound: outbound,
                            isRouteCurrent: { self.wakeRouteCurrent }
                        )
                    }
                },
                resolveLinkAuthority: { AgentSessionLinkRuntimeBridge.sharedLinkAuthority },
                isToolEnabled: { self.enabled }
            )
        }

        func execute(_ args: [String: Value]) async throws -> [String: Value] {
            let result = try await makeService().execute(args: args)
            return try XCTUnwrap(result.objectValue)
        }
    }
}
