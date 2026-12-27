import Combine
import Darwin
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

/// Covers the production server path that repairs a stale Codex catalog when an exact grant is
/// restored, including an inbound-only created lane.
@MainActor
final class AgentSessionLinkCodexCatalogRepairIntegrationTests: XCTestCase {
    private let clientName = AgentProviderKind.openCodeMCPClientID

    func testRestoredOutboundGrantInvalidationRepairsCodexCatalogThroughServerProjection() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: true)
    }

    func testRestoredCreatedLaneInboundGrantRepairsCodexCatalogWithoutOutboundAuthority() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false)
    }

    func testActivatedNoLinkRepairsCatalogOnNextTurn() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .activation)
    }

    func testReducedCatalogUpgradeRepairsOnceAfterQuiescence() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: true, surfaceTransition: .upgrade)
    }

    func testBareOrchestratorCanDiscoverScopeRequestsWithoutAnyGrant() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .orchestrator)
    }

    func testDelegationEligibilityAndForcedRelistPreserveRoleSizedOversightSurface() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .delegation)
    }

    func testToolbarActivationAndRetirementRelistScopeEligibilityWithoutGrantingAuthority() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .toolbar)
    }

    func testIgnoredScopeGrantNotificationRepairsCatalogAfterQuiescence() async throws {
        // With oversight enabled, an eligible session lists session_admin from its first turn, so a
        // scope grant or revocation does not change its surface and needs no repair. The repair
        // path remains for the oversight-disabled surface, where only scope authority lists it.
        for oversightEnabled in [false] {
            try await assertRestoredGrantRepairsCatalog(
                outbound: false, surfaceTransition: .delegationGrant, oversightEnabled: oversightEnabled
            )
        }
    }

    func testIgnoredScopeRevocationNotificationRepairsCatalogAfterQuiescence() async throws {
        // With oversight enabled, an eligible session lists session_admin from its first turn, so a
        // scope grant or revocation does not change its surface and needs no repair. The repair
        // path remains for the oversight-disabled surface, where only scope authority lists it.
        for oversightEnabled in [false] {
            try await assertRestoredGrantRepairsCatalog(
                outbound: false, surfaceTransition: .delegationRevocation, oversightEnabled: oversightEnabled
            )
        }
    }

    private enum SurfaceTransition { case activation, upgrade, orchestrator, delegation, toolbar, delegationGrant, delegationRevocation }

    private func assertRestoredGrantRepairsCatalog(
        outbound: Bool, surfaceTransition: SurfaceTransition? = nil, oversightEnabled: Bool = true
    ) async throws {
        #if DEBUG
            let manager = ServerNetworkManager(
                domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost
            )
            let window = makeWindow()
            WindowStatesManager.shared.registerWindowState(window)
            let runID = UUID()
            let connectionID = UUID()
            let tabID = UUID()
            let conversationID = "restored-oversight-thread"
            let rolloutPath = "/tmp/restored-oversight-rollout.jsonl"

            let registration: MCPDomainToolRegistrationResult
            do {
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                registration = try await AppDomainRuntimeComposition.shared.register(
                    window.mcpServer.windowMCPToolCatalogService
                )
            } catch {
                WindowStatesManager.shared.unregisterWindowState(window)
                throw error
            }
            addTeardownBlock { @MainActor in
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                    anyActive: nil,
                    outbound: nil
                )
                await self.cleanup(
                    manager: manager,
                    runID: runID,
                    connectionID: connectionID,
                    windowID: window.windowID
                )
                await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                WindowStatesManager.shared.unregisterWindowState(window)
            }

            await window.workspaceManager.awaitInitialized()
            try await installRoutingSnapshot(for: tabID, in: window)
            let session = window.agentModeViewModel.session(for: tabID)
            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            session.selectedAgent = .codexExec
            session.hasLoadedPersistedState = true
            session.createdByOverseerSessionID = outbound || surfaceTransition != nil ? nil : UUID()
            session.installRunID(runID)
            session.codexConversationID = conversationID
            session.codexRolloutPath = rolloutPath
            session.codexController = controller
            // Catalog repair begins with an existing restored conversation.
            _ = try XCTUnwrap(window.agentModeViewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
                window.agentModeViewModel,
                tabID: tabID
            )
            let isScopeRepair = surfaceTransition == .delegationGrant || surfaceTransition == .delegationRevocation
            let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
            let scopeSessionID = try XCTUnwrap(session.activeAgentSessionID)
            func grantScope() throws -> UUID {
                let request = try scopes.requestScope(
                    requesterSessionID: scopeSessionID, requesterTabID: tabID,
                    kind: .tree(rootSessionID: scopeSessionID), capabilities: [.observe],
                    guardrails: .init(), reason: nil, idempotencyKey: nil
                ).get()
                let scope = try scopes.approve(
                    requestID: request.id, presentedWindowID: window.windowID,
                    presentedTabID: tabID, presentedSessionID: scopeSessionID
                ).get()
                addTeardownBlock { @MainActor in scopes.revoke(scopeID: scope.id) }
                return scope.id
            }
            var scopeToRevoke: UUID?
            if isScopeRepair {
                let availability = ToolAvailabilityStore.shared
                let wasEnabled = availability.isEnabled(MCPWindowToolName.agentSessionLink)
                XCTAssertTrue(availability.isEnabled(MCPWindowToolName.sessionAdmin))
                await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: oversightEnabled)
                addTeardownBlock { @MainActor in
                    await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: wasEnabled)
                }
                if surfaceTransition == .delegationRevocation { scopeToRevoke = try grantScope() }
            }
            await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: surfaceTransition == .upgrade ? [endpoint] : [], outbound: [])
            if surfaceTransition != nil { session.runState = .running }
            await installAuthoritativePolicy(
                manager: manager,
                runID: runID,
                tabID: tabID,
                windowID: window.windowID,
                allowsAgentExternalControlTools: surfaceTransition == .orchestrator
            )
            await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: runID)
            let testConnection = TestMCPServerConnection()
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connectionID,
                connection: testConnection,
                pendingClientID: clientName
            )
            let applied = await manager.debugApplyPendingPolicy(
                clientName: clientName,
                connectionID: connectionID,
                clientPid: Int(getpid()),
                bootstrapClientName: "repoprompt_ce_cli_debug",
                sessionKey: "catalog-repair-\(runID.uuidString)",
                pidGateTimeout: 0.25,
                requireRunRouting: true
            )
            XCTAssertEqual(applied.outcome, "applied")

            let names = try await manager.debugListToolNames(for: connectionID)
            XCTAssertEqual(names.contains(MCPWindowToolName.agentSessionLink), surfaceTransition == .upgrade)
            let unlinkedProjection = await manager.debugRunCatalogProjection(for: runID)
            let unlinked = try XCTUnwrap(unlinkedProjection)
            XCTAssertEqual(unlinked.hasAgentSessionLink, surfaceTransition == .upgrade)
            XCTAssertEqual(unlinked.hasActiveOutboundLink, false)
            XCTAssertNil(session.codexSessionLinkCatalogRepairCycle?.observedControllerGeneration)
            XCTAssertNotNil(session.codexController)

            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            if surfaceTransition == .orchestrator {
                XCTAssertTrue(names.contains(MCPWindowToolName.sessionAdmin), "Bare orchestrators can request authority, not exercise it")
                XCTAssertFalse(AgentSessionLinkRuntimeBridge.shared.delegationScopes.hasLiveScope(grantedTo: sessionID))
                return
            }
            if surfaceTransition == .toolbar {
                XCTAssertTrue(names.contains(MCPWindowToolName.sessionAdmin), "An eligible session can request a scope from its first turn")
                let host = WindowStatesManager.shared.sessionLinkHost
                let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
                ))
                let bridge = AgentSessionLinkRuntimeBridge(
                    authority: authority, host: host,
                    toolAdvertisementInvalidator: { await manager.notifyToolListChangedForAgentSession($0) }
                )
                bridge.attach(host: host)
                defer { host.attachAgentSessionLinkBridge() }
                let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
                let availability = ToolAvailabilityStore.shared
                let oversightWasEnabled = availability.isEnabled(MCPWindowToolName.agentSessionLink)
                XCTAssertTrue(oversightWasEnabled)
                addTeardownBlock { @MainActor in
                    await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: oversightWasEnabled)
                }
                for (keepScope, disableOversight) in [(false, false), (false, true), (true, true)] {
                    let beforeActivation = await testConnection.notificationCount()
                    let expected = try XCTUnwrap(window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkBootstrapState(for: endpoint))
                    let enabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                    XCTAssertTrue(enabled)
                    let afterActivation = await testConnection.notificationCount()
                    XCTAssertGreaterThan(afterActivation, beforeActivation, "Toolbar consent relists the exact running Agent route")
                    let activatedNames = try await manager.debugListToolNames(for: connectionID)
                    XCTAssertTrue(activatedNames.contains(MCPWindowToolName.sessionAdmin))
                    XCTAssertTrue(activatedNames.contains(MCPWindowToolName.agentSessionLink))
                    // Activation exposes controls but retains targeted bootstrap discovery.
                    XCTAssertTrue(activatedNames.contains(MCPWindowToolName.becomeOverseer))
                    XCTAssertFalse(scopes.hasLiveScope(grantedTo: sessionID), "Opt-in is discovery, not user-granted scope authority")
                    let links = await authority.links(forObserver: sessionID)
                    XCTAssertTrue(links.items.isEmpty, "Toolbar consent never manufactures a link")
                    var scopeID: UUID?
                    if keepScope {
                        let request = try scopes.requestScope(
                            requesterSessionID: sessionID, requesterTabID: tabID,
                            kind: .tree(rootSessionID: sessionID), capabilities: [.observe],
                            guardrails: .init(), reason: nil, idempotencyKey: nil
                        ).get()
                        let scope = try scopes.approve(
                            requestID: request.id, presentedWindowID: window.windowID,
                            presentedTabID: tabID, presentedSessionID: sessionID
                        ).get()
                        scopeID = scope.id
                        addTeardownBlock { @MainActor in scopes.revoke(scopeID: scope.id) }
                    }
                    if disableOversight {
                        await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: false)
                        let disabledNames = try await manager.debugListToolNames(for: connectionID)
                        XCTAssertEqual(disabledNames.contains(MCPWindowToolName.sessionAdmin), keepScope, "Disabled oversight withdraws opt-in-only scope requests, not independently approved scope authority")
                        XCTAssertFalse(disabledNames.contains(MCPWindowToolName.agentSessionLink))
                        XCTAssertFalse(disabledNames.contains(MCPWindowToolName.becomeOverseer))
                        XCTAssertNotNil(session.oversight.overseerActivation, "Availability changes do not retire user consent")
                    }
                    let beforeRetirement = await testConnection.notificationCount()
                    session.oversight.overseerActivation = nil
                    if !disableOversight {
                        try await AsyncTestWait.waitUntil("activation retirement relists the exact Agent route") {
                            await testConnection.notificationCount() > beforeRetirement
                        }
                    }
                    let retiredNames = try await manager.debugListToolNames(for: connectionID)
                    XCTAssertEqual(
                        retiredNames.contains(MCPWindowToolName.sessionAdmin), keepScope || !disableOversight,
                        "Retirement keeps scope requests for an eligible session; disabled oversight keeps only approved scope authority"
                    )
                    XCTAssertFalse(retiredNames.contains(MCPWindowToolName.agentSessionLink), "A durable scope does not fabricate oversight activation or pair grants")
                    XCTAssertEqual(retiredNames.contains(MCPWindowToolName.becomeOverseer), !disableOversight)
                    if let scopeID {
                        scopes.revoke(scopeID: scopeID)
                        let beforeRevoke = await testConnection.notificationCount()
                        await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                        let afterRevoke = await testConnection.notificationCount()
                        XCTAssertGreaterThan(afterRevoke, beforeRevoke, "Scope-only withdrawal relists despite an unchanged oversight fingerprint")
                        let revokedNames = try await manager.debugListToolNames(for: connectionID)
                        XCTAssertFalse(revokedNames.contains(MCPWindowToolName.sessionAdmin))
                    }
                    if disableOversight {
                        await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: true)
                        await manager.notifyToolListChangedForAgentSession(sessionID)
                        let reenabledNames = try await manager.debugListToolNames(for: connectionID)
                        XCTAssertTrue(reenabledNames.contains(MCPWindowToolName.sessionAdmin), "Re-enabling the family restores scope requests for an eligible session")
                        XCTAssertFalse(reenabledNames.contains(MCPWindowToolName.agentSessionLink), "Re-enabling the family cannot revive retired opt-in")
                        XCTAssertTrue(reenabledNames.contains(MCPWindowToolName.becomeOverseer))
                    }
                }
                XCTAssertEqual(session.runID, runID)
                XCTAssertTrue(session.codexController === controller, "Discovery cannot replace a held provider")
                XCTAssertNil(session.oversight.pendingAutoWake, "Opt-in and retirement never manufacture a turn")
                return
            }
            if surfaceTransition == .delegation {
                // An eligible session lists session_admin to request a scope; listing grants nothing.
                XCTAssertTrue(names.contains(MCPWindowToolName.sessionAdmin))
                // Inbound oversight alone is not a scope request/administration grant.
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [endpoint], outbound: [])
                let inboundNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(inboundNames.contains(MCPWindowToolName.agentSessionLink))
                XCTAssertTrue(inboundNames.contains(MCPWindowToolName.sessionAdmin))
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [endpoint], outbound: [endpoint])
                let outboundNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(outboundNames.contains(MCPWindowToolName.sessionAdmin))
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [], outbound: [])
                let noLinkNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(noLinkNames.contains(MCPWindowToolName.sessionAdmin))

                let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
                let request = try scopes.requestScope(
                    requesterSessionID: sessionID, requesterTabID: tabID,
                    kind: .tree(rootSessionID: sessionID), capabilities: [.observe],
                    guardrails: .init(), reason: nil, idempotencyKey: nil
                ).get()
                let scope = try scopes.approve(
                    requestID: request.id, presentedWindowID: window.windowID,
                    presentedTabID: tabID, presentedSessionID: sessionID
                ).get()
                addTeardownBlock { @MainActor in scopes.revoke(scopeID: scope.id) }
                let notificationsBeforeGrant = await testConnection.notificationCount()
                await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                let notificationsAfterGrant = await testConnection.notificationCount()
                XCTAssertGreaterThan(notificationsAfterGrant, notificationsBeforeGrant, "A scope-only grant must relist even when every link fact is unchanged")
                let scopedNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(scopedNames.contains(MCPWindowToolName.sessionAdmin))
                XCTAssertFalse(scopedNames.contains(MCPWindowToolName.agentSessionLink), "A scope does not fabricate pair or activated-overseer authority")
                scopes.revoke(scopeID: scope.id)
                await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                let revokedNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(revokedNames.contains(MCPWindowToolName.sessionAdmin))
                XCTAssertFalse(scopes.hasLiveScope(grantedTo: sessionID), "Listing survives revocation; authority does not")
                XCTAssertEqual(session.runID, runID, "Scope discovery never retargets the run")
                XCTAssertNotNil(session.codexController, "Scope changes do not recycle a running provider")
                return
            }
            let sourceGeneration = session.codexControllerGeneration
            if isScopeRepair {
                XCTAssertEqual(names.contains(MCPWindowToolName.sessionAdmin), surfaceTransition == .delegationRevocation)
                if let scopeToRevoke {
                    scopes.revoke(scopeID: scopeToRevoke)
                } else {
                    _ = try grantScope()
                }
            } else if surfaceTransition == .activation {
                let state = try XCTUnwrap(window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkBootstrapState(for: endpoint))
                XCTAssertTrue(window.agentModeViewModel.agentSessionLinkActivateOverseer(for: endpoint, expected: state))
            } else {
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [endpoint], outbound: outbound ? [endpoint] : [])
            }
            // This connection records notifications but intentionally does not relist: exercise
            // the stale client catalog rather than healing it in the test before reconciliation.
            await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: isScopeRepair)

            let stuckProjection = await manager.debugRunCatalogProjection(for: runID)
            let stuck = try XCTUnwrap(stuckProjection)
            XCTAssertEqual(stuck.hasAgentSessionLink, surfaceTransition == .upgrade)
            if surfaceTransition != nil {
                XCTAssertNotEqual(stuck.expectedSurface, stuck.returnedSurface)
                XCTAssertEqual(stuck.returnedSurface, unlinked.returnedSurface)
                XCTAssertNotNil(session.codexController, "Busy provider is not replaced")
                XCTAssertEqual(session.runID, runID)
                XCTAssertEqual(session.codexSessionLinkCatalogRepairCycle?.observedControllerGeneration, sourceGeneration)
                if isScopeRepair {
                    XCTAssertFalse(stuck.hasAnyActiveLink == true)
                    XCTAssertTrue(AgentSessionLinkCatalogSurface.differs(
                        toolName: MCPWindowToolName.sessionAdmin,
                        expected: stuck.expectedSurface, returned: stuck.returnedSurface
                    ))
                }
                session.runState = .completed
                window.agentModeViewModel.test_codexCoordinator.codexRepairSessionLinkCatalogIfQuiescent(for: session)
            }
            XCTAssertEqual(stuck.hasActiveOutboundLink, outbound)
            XCTAssertEqual(stuck.routeToken?.observerEndpoint, endpoint)
            XCTAssertEqual(stuck.isReady, surfaceTransition == .upgrade, "Schema freshness is not outbound prompt authority")
            XCTAssertNil(session.runID, "the stale process run is retired so cold bootstrap applies")
            XCTAssertNil(session.codexController, "exactly one controller replacement")
            XCTAssertEqual(session.codexConversationID, conversationID)
            XCTAssertEqual(session.codexRolloutPath, rolloutPath)
            XCTAssertEqual(session.codexSessionLinkCatalogRepairCycle?.observedControllerGeneration, sourceGeneration)
            XCTAssertNotEqual(sourceGeneration, session.codexControllerGeneration)
            if surfaceTransition != nil {
                XCTAssertNil(session.oversight.pendingAutoWake, "An empty passive queue never manufactures a continuation")
                XCTAssertEqual(session.oversight.overseerActivation != nil, surfaceTransition == .activation)
                let spentGeneration = session.codexControllerGeneration
                window.agentModeViewModel.test_codexCoordinator.codexRepairSessionLinkCatalogIfQuiescent(for: session)
                XCTAssertEqual(session.codexControllerGeneration, spentGeneration)
                // Production retirement clears the old run's provider PID when its transport
                // terminates (CodexAppServerClient.finishTransportTermination). This no-op controller
                // has no process, and both runs share the XCTest PID, so mirror that clear; otherwise
                // the retired run still looks like a live ancestor and the next bootstrap is
                // correctly refused as ambiguous_run_policy.
                await manager.clearExpectedAgentPID(getpid(), for: clientName, runID: runID)
                // The next ordinary installed run re-lists the full surface; no synthetic turn.
                let nextRunID = UUID()
                let nextConnectionID = UUID()
                session.installRunID(nextRunID)
                session.codexController = LifecycleNoopCodexController(recorder: LifecycleRecorder())
                await installAuthoritativePolicy(manager: manager, runID: nextRunID, tabID: tabID, windowID: window.windowID)
                await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: nextRunID)
                await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: nextConnectionID, connection: TestMCPServerConnection(), pendingClientID: clientName)
                let nextApplied = await manager.debugApplyPendingPolicy(clientName: clientName, connectionID: nextConnectionID, clientPid: Int(getpid()), bootstrapClientName: "repoprompt_ce_cli_debug", sessionKey: "next-\(nextRunID)", pidGateTimeout: 0.25, requireRunRouting: true)
                XCTAssertEqual(nextApplied.outcome, "applied")
                let nextNames = try await manager.debugListToolNames(for: nextConnectionID)
                XCTAssertEqual(nextNames.contains(MCPWindowToolName.agentSessionLink), !isScopeRepair)
                XCTAssertEqual(nextNames.contains(MCPWindowToolName.becomeOverseer), oversightEnabled, "Eligible roles retain targeted bootstrap; disabled oversight still removes it")
                if isScopeRepair {
                    XCTAssertEqual(nextNames.contains(MCPWindowToolName.sessionAdmin), surfaceTransition == .delegationGrant)
                } else if surfaceTransition == .activation {
                    XCTAssertTrue(nextNames.contains(MCPWindowToolName.sessionAdmin), "A still-activated zero-link overseer can request a scope on the next ordinary run")
                }
                let healed = await manager.debugRunCatalogProjection(for: nextRunID)
                XCTAssertEqual(healed?.expectedSurface, healed?.returnedSurface)
                XCTAssertEqual(healed?.returnedSurface, stuck.expectedSurface)
                XCTAssertNil(session.codexSessionLinkCatalogRepairCycle)
                XCTAssertEqual(session.codexConversationID, conversationID)
                XCTAssertEqual(session.codexRolloutPath, rolloutPath)
                await cleanup(manager: manager, runID: nextRunID, connectionID: nextConnectionID, windowID: window.windowID)
            }
        #else
            throw XCTSkip("Run catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    #if DEBUG
        private func installRoutingSnapshot(for tabID: UUID, in window: WindowState) async throws {
            let workspace = window.workspaceManager.createWorkspace(
                name: "Run catalog observation \(UUID().uuidString.prefix(8))",
                repoPaths: [],
                ephemeral: true
            )
            let switchResult = await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "runCatalogObservationInitial"
            )
            XCTAssertEqual(switchResult, .switched)
            let workspaceIndex = try XCTUnwrap(
                window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id }
            )
            window.workspaceManager.workspaces[workspaceIndex].composeTabs = [
                ComposeTabState(id: tabID, name: "Run catalog observation")
            ]
            window.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = tabID
            let reloadResult = await window.workspaceManager.reactivateWorkspaceAfterReplacement(
                window.workspaceManager.workspaces[workspaceIndex],
                reason: "runCatalogObservationTab"
            )
            XCTAssertEqual(reloadResult, .switched)
            let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        }

        private func makeWindow() -> WindowState {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            return window
        }

        private func installAuthoritativePolicy(
            manager: ServerNetworkManager,
            runID: UUID,
            tabID: UUID,
            windowID: Int,
            allowsAgentExternalControlTools: Bool = false
        ) async {
            await manager.installClientConnectionPolicy(
                for: clientName,
                windowID: windowID,
                restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                oneShot: true,
                reason: "Restored oversight catalog repair integration test",
                ttl: 10,
                tabID: tabID,
                runID: runID,
                additionalTools: nil,
                purpose: .agentModeRun,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools,
                requiresExpectedAgentPID: true
            )
        }

        private func cleanup(
            manager: ServerNetworkManager,
            runID: UUID,
            connectionID: UUID,
            windowID: Int
        ) async {
            await manager.clearExpectedAgentPID(getpid(), for: clientName, runID: runID)
            await manager.clearClientConnectionPolicy(for: clientName, windowID: windowID, runID: runID)
            await manager.removeConnection(connectionID)
            await manager.cleanupRunRoutingState(for: runID, windowID: windowID)
        }

    #endif
}

#if DEBUG
    /// Pins RP's live absent-to-present discovery, not any vendor's model-side tool cache.
    @MainActor
    final class AgentSessionLinkLiveDiscoveryTests: XCTestCase {
        func testUserOverseeGrantRefreshesExactAgentRouteDuringHeldProviderTurn() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery()
            }
        }

        func testActivatedTwoLaneContractInSelectedWorkspaceUsesProductionAdmissionAndReturnedCalls() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, contractJourney: true)
            }
        }

        func testHeldDiscoveryOnlyRelistsForAnExplicitMatchingCatalogRetry() throws {
            let detail = "Tool catalog not ready. Please retry."
            let error: [String: Any] = ["code": -32603, "message": "Internal error: " + detail, "data": ["detail": detail]]
            func requestsRetry(_ changes: [String: Any]) throws -> Bool {
                let frame: [String: Any] = ["jsonrpc": "2.0", "id": 17, "error": error]
                let data = try JSONSerialization.data(withJSONObject: frame.merging(changes) { _, new in new })
                return try HeldDiscoveryProvider.requestsCatalogRetry(.init(id: 17, rawJSON: String(decoding: data, as: UTF8.self)))
            }
            XCTAssertTrue(try requestsRetry([:]))
            XCTAssertFalse(try requestsRetry(["id": 18]))
            XCTAssertFalse(try requestsRetry(["result": ["tools": []]]))
            XCTAssertFalse(try requestsRetry(["error": ["code": -32603, "message": detail]]))
            XCTAssertFalse(try requestsRetry(["error": error.merging(["code": -32602]) { _, new in new }]))
            XCTAssertFalse(try requestsRetry(["error": error.merging(["data": ["detail": "Another failure"]]) { _, new in new }]))
        }

        func testBecomeOverseerRefreshesExactAgentRouteWithoutGrantDuringHeldTurn() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true)
            }
        }

        func testFamilyDisableAndReenableBeforeProofSubscriptionRejectsOriginalInvocation() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, originalQualificationFamilyABA: true)
            }
        }

        func testUnrelatedConnectionAndRunPolicyChurnPreservesPendingBootstrap() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, proofMutation: .unrelatedRoute)
            }
        }

        func testExactConnectionPolicyABADuringQualificationRejectsPendingBootstrap() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, proofMutation: .exactConnectionPolicyABA)
            }
        }

        private enum ProofMutation {
            case unrelatedRoute
            case exactConnectionPolicyABA
        }

        func testInboundCreationPromotesReducedCatalogToFullDuringHeldTurn() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(inbound: true)
            }
        }

        /// Serialized app ingress and native event consumption with controlled providers.
        /// Socket approval/full-access inputs are explicit test grants, never inferred from a reply.
        private func exerciseTwoLaneContractInRoutedWorkspace(
            connection: PersistentMCPTestEndpoint, window: WindowState, observerID: UUID, workspaceID: UUID,
            laneCreated: @MainActor (UUID) -> Void,
            controllers: @escaping @MainActor () -> [UUID: MonitorFakeNativeController]
        ) async throws {
            let settings = GlobalSettingsStore.shared
            let originalProfile = settings.globalAgentModelsProfile()
            defer {
                settings.setGlobalAgentModelsProfile(originalProfile, contextBuilderWriteIntent: .preserveExistingOwnership)
                AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
            }
            var profile = originalProfile
            profile.mcpAgentRoleOverrides = ["explore": "claudeCode:sonnet:high"]
            profile.mcpAgentRoleModelParameters = [:]
            settings.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            try await AsyncTestWait.waitUntil("contract model availability") { window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
            AgentModelCatalogRuntime.shared.record([
                AgentModelOption(rawValue: "sonnet:high", displayName: "Contract model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
            ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))

            @MainActor func call(_ tool: String, _ arguments: [String: Any]) async throws -> [String: Any] {
                // _rawJSON controls response presentation, not service arguments.
                var wire = arguments
                wire["_rawJSON"] = true
                let response = try await connection.callTool(name: tool, arguments: wire, timeoutSeconds: 30)
                let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let text = content.compactMap { $0["text"] as? String }.joined()
                return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], response.rawJSON)
            }
            let vm = window.agentModeViewModel
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspaceID, "This contract preserves its ordinary app-owned workspace placement")
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspaceID)
            let foregroundTab = window.promptManager.activeComposeTabID
            let foregroundDraft = window.promptManager.promptText
            XCTAssertNil(window.nsWindow, "The routed caller has no attached presentation window")
            let sentinel = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.name == "Unopened contract sentinel" })
            XCTAssertNil(vm.sessions[sentinel.id], "The unrelated sentinel must start unhydrated")
            var laneIDs: [String] = []
            var laneTabs: [UUID] = []
            var nativeControllers: [MonitorFakeNativeController] = []
            for index in 0 ..< 2 {
                let created = try await call(MCPWindowToolName.agentSessionLink, [
                    "op": "create_lane", "role": "explore", "idempotency_key": "wire-contract-\(index)",
                    "message": "Return exactly LANE_OK."
                ])
                XCTAssertEqual(created["result"] as? String, "created", String(describing: created))
                XCTAssertEqual(created["first_task"] as? String, "delivered", String(describing: created))
                let id = try XCTUnwrap(created["session_id"] as? String)
                let sessionID = try XCTUnwrap(UUID(uuidString: id))
                laneCreated(sessionID)
                try await AsyncTestWait.waitUntil("the created lane reaches the workspace projection") {
                    window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.activeAgentSessionID == sessionID } == true
                }
                let tab = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.activeAgentSessionID == sessionID })
                laneIDs.append(id)
                laneTabs.append(tab.id)
                try await AsyncTestWait.waitUntil("one exact lane receives its first task", timeout: 25) {
                    guard let controller = controllers()[tab.id] else { return false }
                    return await controller.sentCount == 1
                }
                let controller = try XCTUnwrap(controllers()[tab.id])
                let sent = await controller.sentMessages
                XCTAssertEqual(sent.count, 1)
                XCTAssertTrue(sent[0].contains("Return exactly LANE_OK."))
                XCTAssertTrue(sent[0].contains("user_delegated_management"))
                nativeControllers.append(controller)
            }
            XCTAssertEqual(Set(laneIDs).count, 2)
            let initial = try await call(MCPWindowToolName.agentSessionLink, ["op": "poll", "session_ids": laneIDs])
            var rows = try XCTUnwrap(initial["targets"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["session_id"] as? String }, laneIDs)
            XCTAssertEqual(rows.compactMap { ($0["snapshot"] as? [String: Any])?["status"] as? String }, ["running", "running"])
            for controller in nativeControllers {
                await controller.completeLastTurn(text: "LANE_OK")
            }
            // Let both admitted lanes settle after the controlled providers finish their turns.
            try await AsyncTestWait.waitUntil("both native replies settle through the production runner", timeout: 25) {
                laneTabs.allSatisfy { vm.sessions[$0]?.runState.isActive == false }
            }
            for (timeout, expectedResult) in [(5, "changed"), (0, "timeout")] {
                let handles = try rows.map { try XCTUnwrap($0["wait_cursor"] as? String) }
                let waited = try await call(MCPWindowToolName.agentSessionLink, [
                    "op": "wait", "cursors": handles, "until": "change", "timeout_seconds": timeout
                ])
                XCTAssertEqual(waited["result"] as? String, expectedResult)
                rows = try XCTUnwrap(waited["targets"] as? [[String: Any]])
                XCTAssertEqual(rows.compactMap { $0["session_id"] as? String }, laneIDs)
                XCTAssertEqual(rows.compactMap { ($0["snapshot"] as? [String: Any])?["status"] as? String }, ["idle", "idle"])
            }
            for id in laneIDs {
                let transcript = try await call(MCPWindowToolName.agentSessionLink, ["op": "read", "session_id": id])
                let items = try XCTUnwrap(transcript["items"] as? [[String: Any]])
                XCTAssertTrue(items.contains {
                    $0["role"] as? String == "assistant" && ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "LANE_OK"
                }, "Assignment delivery is not proof of the controlled provider's assistant reply")
            }

            let expired = try await call(MCPWindowToolName.agentSessionLink, ["op": "wait", "cursors": ["w_contract_unissued"], "timeout_seconds": 0])
            XCTAssertEqual(expired["result"] as? String, "cursor_expired")
            let next = try XCTUnwrap(expired["next_call"] as? [String: Any])
            XCTAssertEqual(next["tool"] as? String, MCPWindowToolName.agentSessionLink)
            let listed = try await call(MCPWindowToolName.agentSessionLink, XCTUnwrap(next["arguments"] as? [String: Any]))
            let returnedItems = try XCTUnwrap(listed["items"] as? [[String: Any]])
            let recoveredID = try XCTUnwrap(returnedItems.first?["session_id"] as? String)
            let fresh = try await call(MCPWindowToolName.agentSessionLink, ["op": "poll", "session_id": recoveredID])
            var recoveredCursor = try XCTUnwrap(fresh["wait_cursor"] as? String)
            for _ in 0 ..< 2 {
                let waited = try await call(MCPWindowToolName.agentSessionLink, ["op": "wait", "cursors": [recoveredCursor], "timeout_seconds": 0])
                XCTAssertTrue(["changed", "timeout"].contains(waited["result"] as? String ?? ""))
                let targets = try XCTUnwrap(waited["targets"] as? [[String: Any]])
                XCTAssertEqual(targets.compactMap { $0["session_id"] as? String }, [recoveredID])
                recoveredCursor = try XCTUnwrap(targets.first?["wait_cursor"] as? String)
            }
            let scope = try await call(MCPWindowToolName.sessionAdmin, [
                "op": "request_scope", "kind": "workspace", "workspace": workspaceID.uuidString,
                "capabilities": ["observe", "organize"]
            ])
            XCTAssertEqual(scope["result"] as? String, "granted")
            let scopeID = try XCTUnwrap(scope["scope_id"] as? String)
            let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            vm.test_refreshSessionListCache(for: activeWorkspace)
            await vm.test_waitForSessionListCacheRefresh()
            for (id, group) in zip(laneIDs, ["Alpha", "Beta"]) {
                let grouped = try await call(MCPWindowToolName.sessionAdmin, ["op": "set_group", "targets": [id], "group": group])
                XCTAssertEqual(grouped["result"] as? String, "applied")
            }
            let discovery = try await call(MCPWindowToolName.sessionAdmin, ["op": "reorder_groups", "workspace": workspaceID.uuidString])
            XCTAssertEqual(discovery["result"] as? String, "order_required")
            XCTAssertEqual(discovery["current_groups"] as? [String], ["Alpha", "Beta"])
            let reorder = try XCTUnwrap(discovery["next_call"] as? [String: Any])
            XCTAssertEqual(reorder["tool"] as? String, MCPWindowToolName.sessionAdmin)
            let satisfied = try await call(MCPWindowToolName.sessionAdmin, XCTUnwrap(reorder["arguments"] as? [String: Any]))
            XCTAssertEqual(satisfied["result"] as? String, "applied")
            XCTAssertEqual(satisfied["state_satisfied"] as? Bool, true)
            XCTAssertEqual(satisfied["changed_count"] as? Int, 0)
            let cleared = try await call(MCPWindowToolName.sessionAdmin, ["op": "set_group", "targets": laneIDs, "group": ""])
            XCTAssertEqual(cleared["changed_count"] as? Int, 2)
            // The organizer changes the window's rows and schedules their canonical write.
            // Settle that write before exercising the retirement fence for unpublished lane edits.
            let workspaceManager = window.workspaceManager
            let groupSave = await workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
            guard groupSave.acceptedForLifecycleAdmission else {
                return XCTFail("The lane group clears must publish before retirement: \(groupSave)")
            }
            let publishedWorkspace = await workspaceManager.durableWorkspaceForMutationReadback(workspaceID: workspaceID)
            let saved = try XCTUnwrap(publishedWorkspace)
            for tabID in laneTabs {
                let lane = try XCTUnwrap(saved.composeTabs.first { $0.id == tabID })
                XCTAssertNil(lane.sidebarGroup)
                XCTAssertNil(lane.sidebarGroupOrder)
            }
            // Idle is a presentation state. Retirement also requires the originating lane owner to settle.
            let laneEndpoints = try laneTabs.map { tabID in
                try XCTUnwrap(vm.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID))
            }
            try await AsyncTestWait.waitUntil("both lane owners are ready for retirement", timeout: 15) {
                laneEndpoints.allSatisfy { WindowStatesManager.shared.sessionLinkHost.agentSessionLinkRetirementReadiness(endpoint: $0) }
            }
            let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
            let presentation = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let beforeRetirement = presentation.projectionObservationStateForTesting.generation
            let peerPrompt = "Peer draft edited during retirement"
            let firstLaneID = try XCTUnwrap(laneIDs.first.flatMap(UUID.init(uuidString:)))
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: firstLaneID, expectedWorkspaceID: workspaceID)
            else { return XCTFail("Retirement must start with an exact lane writer") }
            let persistence = writer.scope.persistence
            let saver = persistence.saver
            var peerEditCommitted = false
            defer { persistence.saver = saver }
            if activeWorkspace.isSystemWorkspace {
                let peer = DomainWorkspaceAuthorityClient(store: store, windowID: -1473)
                persistence.saver = { payload, workspace, count in
                    if payload.id == firstLaneID, !peerEditCommitted {
                        let snapshot = await peer.canonicalWorkspaceSnapshot(workspaceID)
                        let baseline = try XCTUnwrap(snapshot)
                        var changed = try JSONDecoder().decode(WorkspaceModel.self, from: baseline.document.documentBytes)
                        let sentinelIndex = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == sentinel.id })
                        changed.composeTabs[sentinelIndex].promptText = peerPrompt
                        let written = try await peer.replaceWorkingFailClosed(
                            changed, fileURL: baseline.document.fileURL, expectedWorkspaceRevision: baseline.revisions.workingRevision
                        )
                        XCTAssertEqual(written.disposition, .applied)
                        peerEditCommitted = written.disposition == .applied
                    }
                    return try await saver(payload, workspace, count)
                }
                writer.session.isDirty = true
            }
            for id in laneIDs {
                let retired = try await call(MCPWindowToolName.agentSessionLink, ["op": "retire_lane", "session_id": id])
                XCTAssertEqual(retired["result"] as? String, "retired", "Retirement receipt: \(retired)")
            }
            let catalog = await store.snapshot()
            let canonical = catalog.workspaces.first { $0.document.workspaceID == workspaceID }
            let archivedIDs = canonical?.document.metadata.agentIdentityClaims.filter { $0.location == .stashed }.map(\.tabID) ?? []
            XCTAssertTrue(Set(laneTabs).isSubset(of: archivedIDs), "The authority commits archive placement independently of the window")
            if activeWorkspace.isSystemWorkspace {
                XCTAssertTrue(peerEditCommitted, "The required lane save must cross a peer workspace write")
                let document = try XCTUnwrap(canonical?.document.documentBytes)
                let model = try JSONDecoder().decode(WorkspaceModel.self, from: document)
                XCTAssertEqual(model.composeTabs.first { $0.id == sentinel.id }?.promptText, peerPrompt)
            }
            let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertTrue(laneTabs.allSatisfy { id in active.stashedTabs.contains { $0.tab.id == id } })
            XCTAssertTrue(laneTabs.allSatisfy { id in !active.composeTabs.contains { $0.id == id } })
            let released = try await call(MCPWindowToolName.sessionAdmin, ["op": "release_scope", "scope_id": scopeID])
            XCTAssertEqual(released["result"] as? String, "released")
            let remaining = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observerID)
            XCTAssertTrue(remaining.items.isEmpty)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspaceID, "The lane journey must preserve the selected workspace")
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspaceID)
            XCTAssertEqual(window.promptManager.activeComposeTabID, foregroundTab)
            XCTAssertEqual(window.promptManager.promptText, foregroundDraft)
            XCTAssertNil(window.nsWindow, "The tool journey must not attach a presentation window")
            if activeWorkspace.isSystemWorkspace {
                let observer = DomainWorkspaceProjectionObserver(bridge: presentation)
                let checkpoint = await observer.waitForProjection(
                    afterGeneration: beforeRetirement, through: catalog.publicationSequence,
                    requireCatalogApplication: true
                )
                _ = try XCTUnwrap(checkpoint, "The window must apply the canonical catalog after lane retirement")
            }
            let finalSentinel = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.id == sentinel.id })
            XCTAssertEqual(finalSentinel.name, sentinel.name)
            XCTAssertEqual(finalSentinel.promptText, activeWorkspace.isSystemWorkspace ? peerPrompt : sentinel.promptText)
            XCTAssertEqual(finalSentinel.activeAgentSessionID, sentinel.activeAgentSessionID)
            XCTAssertNil(vm.sessions[sentinel.id], "The unrelated sentinel must remain unhydrated")
        }

        private func assertCatalogRetry(
            _ response: PersistentMCPTestRPCResponse,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(response.rawJSON.utf8)) as? [String: Any],
                response.rawJSON, file: file, line: line
            )
            XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id, file: file, line: line)
            XCTAssertNil(object["result"], response.rawJSON, file: file, line: line)
            let error = try XCTUnwrap(object["error"] as? [String: Any], response.rawJSON, file: file, line: line)
            XCTAssertEqual((error["code"] as? NSNumber)?.intValue, -32603, response.rawJSON, file: file, line: line)
            XCTAssertEqual(
                (error["data"] as? [String: Any])?["detail"] as? String,
                "Tool catalog not ready. Please retry.",
                response.rawJSON, file: file, line: line
            )
        }

        private func exerciseLiveDiscovery(
            activate: Bool = false, inbound: Bool = false, originalQualificationFamilyABA: Bool = false,
            proofMutation: ProofMutation? = nil, contractJourney: Bool = false, withoutSelectingWorkspace: Bool = false
        ) async throws {
            let originalFullAccess = OverseerGlobalAutoApprove.isEnabled
            if contractJourney { OverseerGlobalAutoApprove.isEnabled = { true } }
            defer { OverseerGlobalAutoApprove.isEnabled = originalFullAccess }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let manager = ServerNetworkManager.shared
            let provider = HeldDiscoveryProvider()
            var laneControllers: [UUID: MonitorFakeNativeController] = [:]
            var laneConnections: [UUID] = []
            let runtime = AppDomainRuntimeComposition.shared.runtime
            let window = if contractJourney {
                WindowState(
                    domainRuntime: runtime, visibleAgentProviderResources: .live(),
                    mcpTransport: WindowState.sharedMCPService, visibleClaudeControllerFactory: { _, tabID, _, _ in
                        let controller = MonitorFakeNativeController { receipt in
                            let connection = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: tabID)
                            laneConnections.append(connection)
                        }
                        laneControllers[tabID] = controller
                        return controller
                    }
                )
            } else {
                WindowState(domainRuntime: runtime)
            }
            WindowStatesManager.shared.registerWindowState(window)
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            let clientName = AgentProviderKind.claudeMCPClientID
            let runID = UUID()
            var transport: PersistentMCPTestEndpoint?
            var heldPolicy: MCPRunRoutingCleanupReceipt?
            let productionWireAdmission = contractJourney
            var grant: DomainAgentSessionLinkReference?
            let catalogGate = DiscoveryCatalogGate()
            let disabledCatalogGate = DiscoveryCatalogGate()
            let qualificationGate = DiscoveryCatalogGate()
            var pendingBootstrap: Task<PersistentMCPTestRPCResponse, Error>?
            let unrelatedRunID = UUID()
            let unrelatedClientName = "proof-unrelated-\(UUID())"
            var unrelatedTransport: PersistentMCPTestEndpoint?
            var catalogDisabledForTesting = false
            var delayedCatalog: Task<PersistentMCPTestRPCResponse, Error>?
            var fixtureWorkspaceID: UUID?
            var fixtureStorageDirectory: URL?
            var runRouteID = window.windowID
            var initialSystemWorkspace: WorkspaceModel?
            var initialSystemStorage: DomainWorkspaceSnapshot?
            var initialSystemFixtureSessions: [UUID] = []
            let registration = try await AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService)
            let cleanup: @MainActor () async -> Void = {
                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting(nil)
                await qualificationGate.release()
                _ = await pendingBootstrap?.result
                await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.becomeOverseer, operation: nil)
                await catalogGate.release()
                await disabledCatalogGate.release()
                _ = await delayedCatalog?.result
                if catalogDisabledForTesting { await manager.setEnabled(true) }
                if let grant { await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation) }
                await provider.shutdown()
                for controller in laneControllers.values {
                    await controller.shutdown()
                }
                for connectionID in laneConnections {
                    await manager.debugRemoveConnection(connectionID)
                }
                if productionWireAdmission {
                    await manager.clearExpectedAgentPID(getpid(), for: clientName, runID: runID, registration: heldPolicy)
                }
                if let unrelatedTransport {
                    unrelatedTransport.client.close()
                    await unrelatedTransport.connectionManager.stop()
                    await manager.debugRemoveConnection(unrelatedTransport.connectionID)
                }
                if case .unrelatedRoute? = proofMutation {
                    await manager.clearClientConnectionPolicy(for: unrelatedClientName, windowID: window.windowID, runID: unrelatedRunID)
                    await manager.cleanupRunRoutingState(for: unrelatedRunID, windowID: window.windowID)
                }
                if let transport {
                    transport.client.close()
                    await transport.connectionManager.stop()
                    await manager.debugRemoveConnection(transport.connectionID)
                }
                await manager.clearClientConnectionPolicy(for: clientName, windowID: runRouteID, runID: runID)
                await manager.cleanupRunRoutingState(for: runID, windowID: runRouteID)
                await window.agentModeViewModel.test_retireAndCancelFixture()
                await window.tearDown()
                if let initialSystemWorkspace, let initialSystemStorage {
                    let client = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                    for sessionID in initialSystemFixtureSessions {
                        do {
                            try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: initialSystemWorkspace)
                            let remaining = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: initialSystemWorkspace)
                            XCTAssertNil(remaining, "Fixture session must be removed from storage")
                        } catch {
                            XCTFail("Fixture session cleanup failed: \(error)")
                        }
                    }
                    do {
                        let fileURL = window.workspaceManager.workspaceFileURL(for: initialSystemWorkspace)
                        let currentValue = await client.canonicalWorkspaceSnapshot(initialSystemWorkspace.id)
                        let current = try XCTUnwrap(currentValue)
                        if current.document.contentDigest != initialSystemStorage.document.contentDigest || current.revisions.dirtyRevision != nil {
                            let restore = try await client.saveFailClosed(
                                initialSystemStorage.document,
                                expectedWorkspaceRevision: current.revisions.workingRevision,
                                expectedContentDigest: current.document.contentDigest
                            )
                            let restored = try XCTUnwrap(restore.finalOutcome)
                            XCTAssertTrue(
                                restored.disposition == .applied || restored.disposition == .unchanged,
                                "Restore only the pre-existing system workspace document: \(restored)"
                            )
                        }
                        let maybeRestoredSnapshot = await client.canonicalWorkspaceSnapshot(initialSystemWorkspace.id)
                        let restoredSnapshot = try XCTUnwrap(maybeRestoredSnapshot)
                        XCTAssertEqual(try Data(contentsOf: fileURL), restoredSnapshot.document.documentBytes)
                        let decoded = try await WorkspaceFileDecodeCache.shared.documentPreparation.decode([restoredSnapshot])
                        let restoredWorkspace = try XCTUnwrap(decoded.models[initialSystemWorkspace.id])
                        XCTAssertEqual(restoredWorkspace.composeTabs, initialSystemWorkspace.composeTabs)
                        XCTAssertEqual(restoredWorkspace.stashedTabs, initialSystemWorkspace.stashedTabs)
                        XCTAssertEqual(restoredWorkspace.activeComposeTabID, initialSystemWorkspace.activeComposeTabID)
                    } catch {
                        XCTFail("System-workspace fixture cleanup failed: \(error)")
                    }
                }
                if let fixtureWorkspaceID {
                    let client = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                    let deleted = await client.delete(workspaceID: fixtureWorkspaceID, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied, "Fixture-owned canonical workspace must be deleted")
                }
                if let fixtureStorageDirectory, FileManager.default.fileExists(atPath: fixtureStorageDirectory.path) {
                    do {
                        try FileManager.default.removeItem(at: fixtureStorageDirectory)
                    } catch {
                        XCTFail("Fixture storage cleanup failed: \(error)")
                    }
                }
                await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            do {
                await window.workspaceManager.awaitInitialized()
                let observerTab = UUID()
                let targetTab = UUID()
                let observerID = UUID()
                let targetID = UUID()
                var workspace: WorkspaceModel
                let client = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                if withoutSelectingWorkspace {
                    await window.workspaceManager.waitUntilPostSwitchGitDataLoadComplete()
                    let selectedID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
                    let snapshotValue = await client.canonicalWorkspaceSnapshot(selectedID)
                    let snapshot = try XCTUnwrap(snapshotValue, "The ordinary startup selection must have canonical authority")
                    workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                    XCTAssertEqual(workspace.id, selectedID)
                    XCTAssertNil(snapshot.revisions.dirtyRevision)
                    let fixtureNames: Set = ["User-created planning chat", "Harmless idle target", "Unopened contract sentinel"]
                    guard workspace.isSystemWorkspace,
                          !workspace.composeTabs.contains(where: { fixtureNames.contains($0.name) }),
                          !workspace.stashedTabs.contains(where: { fixtureNames.contains($0.tab.name) })
                    else {
                        throw MCPError.internalError("Expected an initialized System workspace without leftover contract fixture tabs")
                    }
                    initialSystemWorkspace = workspace
                    initialSystemStorage = snapshot
                } else {
                    workspace = WorkspaceModel(name: "Live discovery", repoPaths: [])
                }
                if !withoutSelectingWorkspace {
                    fixtureStorageDirectory = window.workspaceManager.workspaceFileURL(for: workspace).deletingLastPathComponent()
                }
                let fixtureTabs = [
                    ComposeTabState(id: observerTab, name: "User-created planning chat", activeAgentSessionID: observerID),
                    ComposeTabState(id: targetTab, name: "Harmless idle target", activeAgentSessionID: targetID)
                ]
                workspace.composeTabs = withoutSelectingWorkspace ? workspace.composeTabs + fixtureTabs : fixtureTabs
                if contractJourney {
                    workspace.composeTabs.append(ComposeTabState(
                        name: "Unopened contract sentinel", activeAgentSessionID: UUID(),
                        promptText: "Unrelated sentinel draft"
                    ))
                }
                workspace.activeComposeTabID = observerTab
                // Restoration must earn both runtime readiness and owner-valid placement metadata.
                // A fabricated loaded latch has no index row until an unrelated debounced save wins.
                let ownedTabs = workspace.composeTabs.filter { tab in
                    initialSystemWorkspace?.composeTabs.contains(where: { $0.id == tab.id }) != true
                }
                if withoutSelectingWorkspace { initialSystemFixtureSessions = ownedTabs.compactMap(\.activeAgentSessionID) }
                for tab in ownedTabs {
                    let payload = try AgentSession(
                        id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: workspace.id,
                        composeTabID: tab.id, name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue,
                        autoWakeOnOversightUpdates: false
                    )
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                }
                let created: DomainCommandOutcome
                if let initialSystemStorage {
                    let proposal = try await client.saveFailClosed(
                        workspace, fileURL: initialSystemStorage.document.fileURL,
                        expectedWorkspaceRevision: initialSystemStorage.revisions.workingRevision,
                        expectedContentDigest: initialSystemStorage.document.contentDigest
                    )
                    created = try XCTUnwrap(proposal.finalOutcome)
                } else {
                    created = try await client.create(workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace))
                }
                guard created.disposition == .applied else {
                    throw MCPError.internalError("Discovery fixture workspace creation failed: \(created.diagnostic ?? created.disposition.rawValue)")
                }
                if !withoutSelectingWorkspace { fixtureWorkspaceID = workspace.id }
                let presentation = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await presentation.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                if !withoutSelectingWorkspace {
                    let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                    guard switched.didSwitch else {
                        throw MCPError.internalError("Contract workspace switch failed")
                    }
                }
                let vm = window.agentModeViewModel
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adopted)
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let initialWorkspaceID = window.workspaceManager.activeWorkspaceID
                let initialTabID = window.promptManager.activeComposeTabID
                let initialDraft = window.promptManager.promptText
                if contractJourney {
                    XCTAssertEqual(initialWorkspaceID, workspace.id)
                    if withoutSelectingWorkspace {
                        XCTAssertEqual(initialWorkspaceID, initialSystemWorkspace?.id, "No workspace selection is required after ordinary app initialization")
                    }
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspace.id)
                    XCTAssertNil(window.nsWindow, "Fixture setup routes a workspace without attaching an NSWindow")
                    // The observer represents an already-active Agent Mode session. Enter through
                    // the real UI lifecycle and wait for its ordinary workspace-switch fence.
                    vm.setAgentModeActive(true)
                    try await AsyncTestWait.waitUntil("Agent Mode workspace restoration settles") {
                        !vm.workspaceSwitchInFlight
                    }
                    let activeAdoption = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(activeAdoption, "Agent Mode must settle the ordinary workspace activation before binding")
                    await vm.test_waitForSessionListCacheRefresh()
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, initialWorkspaceID)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, initialTabID)
                    XCTAssertEqual(window.promptManager.promptText, initialDraft)
                }
                let observer = await vm.ensureSessionReady(tabID: observerTab, reconnectActiveProviders: false)
                let target = await vm.ensureSessionReady(tabID: targetTab, reconnectActiveProviders: false)
                if contractJourney {
                    try vm.test_refreshSessionListCache(for: XCTUnwrap(window.workspaceManager.activeWorkspace))
                    await vm.test_waitForSessionListCacheRefresh()
                }
                for (session, expectedID) in [(observer, observerID), (target, targetID)] {
                    XCTAssertEqual(session.activeAgentSessionID, expectedID)
                    XCTAssertEqual(session.selectedAgent, .claudeCode)
                    XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
                    XCTAssertEqual(vm.ownerValidatedSessionIndex[expectedID]?.tabID, session.tabID)
                    let projector = SpawnProvenanceDelegationMembershipProjector.production(worktreeOwnership: bridge.worktreeOwnership)
                    XCTAssertEqual(projector.pointResolutionState(for: expectedID), .unique)
                    XCTAssertFalse(projector.authorityConflictInAncestry(of: expectedID))
                }
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: observerTab)
                runRouteID = endpoint.windowID
                let routeBindings = vm.runtimeHost.route.runRouteBindings
                XCTAssertEqual(vm.runtimeHost.routeID, runRouteID)
                XCTAssertNil(observer.parentSessionID)
                XCTAssertFalse(observer.isMCPOriginated)
                XCTAssertNil(observer.mcpControlContext)
                XCTAssertFalse(vm.isMCPControlled(tabID: observerTab))
                let initialLinks = await authority.links(forObserver: observerID)
                XCTAssertTrue(initialLinks.items.isEmpty)
                if inbound {
                    guard case .added = await bridge.addMonitorLink(observerSessionID: targetID, rawTargetSessionID: observerID.uuidString) else {
                        throw DiscoveryFailure.overseeRefused
                    }
                    let links = await authority.links(forObserver: targetID)
                    let link = try XCTUnwrap(links.items.first)
                    grant = .init(linkID: link.linkID, generation: link.generation)
                }

                observer.installRunID(runID)
                observer.claudeController = provider
                observer.runState = .running
                _ = observer.beginRunAttempt(source: "held-provider-route")
                // Install the ordinary restricted Agent policy BEFORE initialize/tools/list. This
                // transport is never an external unrestricted caller that is converted after the fact.
                let origin = vm.runtimeHost
                let routingOwner = origin.workspaceActivation == nil ? nil : origin.route
                let policyReceipt = await manager.installClientConnectionPolicy(
                    for: clientName, windowID: runRouteID,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                    reason: "Live Oversee discovery regression", ttl: 60, tabID: observerTab,
                    runID: runID, additionalTools: nil, purpose: .agentModeRun,
                    taskLabelKind: nil, allowsAgentExternalControlTools: false, requiresExpectedAgentPID: productionWireAdmission,
                    routingOwner: routingOwner,
                    originatingContextSource: routingOwner == nil ? nil : origin.originatingContextSource
                )
                let registration = try XCTUnwrap(policyReceipt, "The held provider must have originating route admission")
                heldPolicy = routingOwner == nil ? nil : registration
                defer {
                    origin.route.test_afterExpectedPIDPolicyArmed = nil
                    origin.route.test_existingProcessForBootstrap = nil
                }
                await manager.setEnabled(true)
                let peerPID = getpid()
                if productionWireAdmission {
                    await manager.registerExpectedAgentPID(peerPID, for: clientName, runID: runID, registration: heldPolicy)
                }
                let connection = try await PersistentMCPTestEndpoint.make(
                    label: "held-provider", networkManager: manager,
                    clientName: clientName, useProductionAgentAdmission: productionWireAdmission,
                    requiredToolNames: [MCPWindowToolName.readFile]
                )
                transport = connection
                await provider.attach(connection)
                let turnID = try await provider.sendUserMessage("Hold this synthetic turn until the test releases it.")
                let heldTurn = await provider.heldTurnSnapshot
                XCTAssertEqual(heldTurn.activeTurnID, turnID)
                let routeBefore = await manager.authoritativeRunCatalogRouteToken(runID: runID, windowID: runRouteID, tabID: observerTab)
                let route = try XCTUnwrap(routeBefore)
                XCTAssertEqual(route.connectionID, connection.connectionID)
                XCTAssertEqual(route.observerEndpoint, endpoint)
                let retryRoute = contractJourney ? route : nil
                let before = try await provider.listTools(retryRoute: retryRoute)
                XCTAssertEqual(before.contains(MCPWindowToolName.agentSessionLink), inbound || contractJourney)
                XCTAssertTrue(before.contains(MCPWindowToolName.becomeOverseer), "Inbound discovery requests no additional authority")
                let beforeDefinitions = try await provider.definitions(
                    wireCaptureName: inbound ? "inbound-before" : (activate ? "activation-before" : "grant-before"),
                    retryRoute: retryRoute
                )
                try DiscoveryArtifactCapture.write(beforeDefinitions, name: inbound ? "inbound-before" : (activate ? "activation-before" : "grant-before"))
                if inbound {
                    let reduced = try XCTUnwrap(beforeDefinitions.first { $0["name"] as? String == MCPWindowToolName.agentSessionLink })
                    XCTAssertEqual(DiscoveryArtifactCapture.operations(reduced), ["set_waiting_on", "request_attention", "message_overseer", "create_lane"])
                }
                let policy = await manager.debugConnectionPolicyState(for: connection.connectionID)
                XCTAssertEqual(policy.purpose, .agentModeRun)
                XCTAssertEqual(policy.windowID, runRouteID)
                XCTAssertEqual(policy.restrictedTools, AgentModeMCPToolPolicy.restrictedTools)
                XCTAssertEqual(routeBindings.connectionIDByRunID[runID], connection.connectionID)

                if contractJourney {
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspace.id)
                    let activation = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: [:])
                    let activated = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: activation)["result"] as? [String: Any])
                    XCTAssertNotEqual(activated["isError"] as? Bool, true, activation.rawJSON)
                    XCTAssertNotNil(observer.oversight.overseerActivation)
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty, "Bootstrap grants no target authority")
                    let refreshed = try await provider.listTools(retryRoute: route)
                    XCTAssertTrue(refreshed.contains(MCPWindowToolName.agentSessionLink))
                    try await exerciseTwoLaneContractInRoutedWorkspace(
                        connection: connection, window: window, observerID: observerID, workspaceID: workspace.id,
                        laneCreated: { if withoutSelectingWorkspace { initialSystemFixtureSessions.append($0) } },
                        controllers: { laneControllers }
                    )
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, initialWorkspaceID)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspace.id)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, initialTabID)
                    XCTAssertEqual(window.promptManager.promptText, initialDraft)
                    let finalTurn = await provider.heldTurnSnapshot
                    XCTAssertEqual(finalTurn, heldTurn)
                    await cleanup()
                    return
                }

                if originalQualificationFamilyABA || proofMutation != nil {
                    let registered = expectation(description: "Exact observed proof registered before async qualification")
                    await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting { _, sampledEndpoint in
                        guard sampledEndpoint == endpoint else { return }
                        registered.fulfill()
                        await qualificationGate.hold()
                    }
                    pendingBootstrap = Task {
                        try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: [:], timeoutSeconds: 5)
                    }
                    await fulfillment(of: [registered], timeout: 2)
                    if let proofMutation {
                        switch proofMutation {
                        case .unrelatedRoute:
                            target.installRunID(unrelatedRunID)
                            await manager.installClientConnectionPolicy(
                                for: unrelatedClientName, windowID: window.windowID,
                                restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                                reason: "Unrelated route churn while bootstrap is parked", ttl: 60, tabID: targetTab,
                                runID: unrelatedRunID, additionalTools: nil, purpose: .agentModeRun,
                                taskLabelKind: nil, allowsAgentExternalControlTools: false
                            )
                            let unrelated = try await PersistentMCPTestEndpoint.make(
                                label: "unrelated-proof-route", networkManager: manager,
                                clientName: unrelatedClientName, requiredToolNames: [MCPWindowToolName.readFile]
                            )
                            unrelatedTransport = unrelated
                            let unrelatedPolicy = await manager.debugConnectionPolicyState(for: unrelated.connectionID)
                            XCTAssertEqual(unrelatedPolicy.purpose, .agentModeRun)
                            XCTAssertEqual(unrelatedPolicy.windowID, window.windowID)
                            unrelated.client.close()
                            await unrelated.connectionManager.stop()
                            await manager.debugRemoveConnection(unrelated.connectionID)
                            unrelatedTransport = nil
                            await manager.clearClientConnectionPolicy(for: unrelatedClientName, windowID: window.windowID, runID: unrelatedRunID)
                            await manager.cleanupRunRoutingState(for: unrelatedRunID, windowID: window.windowID)
                        case .exactConnectionPolicyABA:
                            await manager.debugSetAdditionalTools(
                                for: connection.connectionID, additionalTools: policy.additionalTools.union([MCPWindowToolName.getFileTree])
                            )
                            await manager.debugSetAdditionalTools(for: connection.connectionID, additionalTools: policy.additionalTools)
                            let restored = await manager.debugConnectionPolicyState(for: connection.connectionID)
                            XCTAssertEqual(restored.additionalTools, policy.additionalTools)
                        }
                        let routeAfter = await manager.authoritativeRunCatalogRouteToken(runID: runID, windowID: runRouteID, tabID: observerTab)
                        XCTAssertEqual(routeAfter, route, "The original exact route remains current; policy ABA must still revoke its old proof")
                        let policyAfter = await manager.debugConnectionPolicyState(for: connection.connectionID)
                        XCTAssertEqual(policyAfter.restrictedTools, policy.restrictedTools)
                        XCTAssertEqual(policyAfter.additionalTools, policy.additionalTools)
                        XCTAssertEqual(policyAfter.purpose, policy.purpose)
                        XCTAssertEqual(policyAfter.windowID, policy.windowID)
                        await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting(nil)
                        await qualificationGate.release()
                        let response = try await XCTUnwrap(pendingBootstrap).value
                        let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                        let links = await authority.links(forObserver: observerID)
                        XCTAssertTrue(links.items.isEmpty, "Bootstrap never manufactures a link")
                        switch proofMutation {
                        case .unrelatedRoute:
                            XCTAssertNotEqual(result["isError"] as? Bool, true, "Unrelated connection/run churn must not revoke this invocation: \(response.rawJSON)")
                            XCTAssertNotNil(observer.oversight.overseerActivation)
                            let tools = try await provider.listTools()
                            XCTAssertTrue(tools.contains(MCPWindowToolName.agentSessionLink))
                            XCTAssertTrue(tools.contains(MCPWindowToolName.becomeOverseer), "Targeted bootstrap remains available after activation")
                        case .exactConnectionPolicyABA:
                            XCTAssertEqual(result["isError"] as? Bool, true, "Exact-connection policy ABA must latch revocation: \(response.rawJSON)")
                            XCTAssertNil(observer.oversight.overseerActivation)
                        }
                        await cleanup()
                        return
                    }
                    let store = ToolAvailabilityStore.shared
                    let beforeDisabled = store.disabledTools
                    let beforePersisted = UserDefaults.standard.object(forKey: "mcp.disabledTools") as? [String]
                    XCTAssertTrue(store.isEnabled(MCPWindowToolName.agentSessionLink))
                    var disabledProposals: [Bool] = []
                    let availabilityProbeToken = store.addEffectiveDisabledToolsWillChangeObserver(emitInitial: true) { names in
                        disabledProposals.append(names.contains(MCPWindowToolName.agentSessionLink))
                    }
                    defer { store.removeEffectiveDisabledToolsWillChangeObserver(availabilityProbeToken) }
                    // Keep the original RED schedule's gate after registry insertion. Observation
                    // now precedes the first network check, so this withdrawal must already be latched.
                    // Exercise both synchronous mutations without defaults or delayed broadcast work.
                    store.debugDisableAndReenableWithoutPersistenceForTesting(MCPWindowToolName.agentSessionLink)
                    XCTAssertEqual(disabledProposals, [false, true, false], "Withdrawal and restoration both completed during registered proof qualification")
                    XCTAssertEqual(store.disabledTools, beforeDisabled)
                    XCTAssertEqual(UserDefaults.standard.object(forKey: "mcp.disabledTools") as? [String], beforePersisted)
                    await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting(nil)
                    await qualificationGate.release()
                    let response = try await XCTUnwrap(pendingBootstrap).value
                    let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                    let links = await authority.links(forObserver: observerID)
                    XCTAssertTrue(links.items.isEmpty, "Bootstrap must never manufacture a link")
                    XCTAssertEqual(result["isError"] as? Bool, true, "Original invocation crossed a family withdrawal during qualification: \(response.rawJSON)")
                    XCTAssertNil(observer.oversight.overseerActivation, "Disable/re-enable at the original qualification gate must invalidate the invocation")
                    await cleanup()
                    return
                }

                if activate {
                    // Network-owner proof test through a real admitted invocation, before opt-in.
                    // The override only tests the commit fence; it never activates or invents grants.
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.becomeOverseer) {
                        let invocation = try MCPInvocationContextBridge.require(
                            toolName: MCPWindowToolName.becomeOverseer, expectedWindowID: endpoint.windowID
                        )
                        let observed = await MCPBecomeOverseerActivationProof.prepareObservingFamily(
                            invocation: invocation, endpoint: endpoint
                        )
                        let observedProof = try XCTUnwrap(observed)
                        let issued = await manager.issueBecomeOverseerActivationProof(
                            invocation: invocation, endpoint: endpoint, observedProof: observedProof
                        )
                        let proof = try XCTUnwrap(issued)
                        await manager.setEnabled(false)
                        await manager.setEnabled(true)
                        let committed = await proof.commitIfCurrent(invocation: invocation, endpoint: endpoint) { true }
                        proof.invalidate()
                        return .object(["committed": .bool(committed)])
                    }
                    let deniedCommit = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: ["_rawJSON": true], timeoutSeconds: 2)
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.becomeOverseer, operation: nil)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: deniedCommit)
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, deniedCommit.rawJSON)
                    let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                    let text = content.compactMap { $0["text"] as? String }.joined()
                    let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    XCTAssertEqual(payload["committed"] as? Bool, false, "Global disable/re-enable must not resurrect the synchronous commit fence")
                    XCTAssertNil(observer.oversight.overseerActivation)
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty)
                }

                let received = expectation(description: "Actual tools/list_changed frame on the provider's socket")
                received.assertForOverFulfill = false
                let frames = DiscoveryNotificationFrames()
                connection.client.observeNotifications { data in
                    if frames.captureListChanged(data) { received.fulfill() }
                }
                if activate {
                    let paused = expectation(description: "tools/list sampled bootstrap before activation")
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting {
                        await catalogGate.hold { paused.fulfill() }
                    }
                    delayedCatalog = Task { try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2) }
                    await fulfillment(of: [paused], timeout: 2)
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                }
                // Catalog/activation requests and notification waits retain their two-second watchdogs.
                // Prove refresh is independent of turn completion and the deliberately held catalog
                // response; aggregate elapsed time also includes their serial setup and actor hops.
                let clock = ContinuousClock()
                let start = clock.now
                var expectedTargetID = targetID
                if activate {
                    let response = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: [:], timeoutSeconds: 2)
                    let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty, "Activation manufactures no grants")
                    XCTAssertNotNil(observer.oversight.overseerActivation)
                } else if !inbound {
                    let added = await bridge.addMonitorLink(observerSessionID: observerID, rawTargetSessionID: targetID.uuidString)
                    guard case .added = added else {
                        XCTFail("Real user Oversee Add failed: \(added)")
                        throw DiscoveryFailure.overseeRefused
                    }
                }
                if inbound {
                    window.apiSettingsViewModel.isClaudeCodeConnected = true
                    try await AsyncTestWait.waitUntil("fixture destination availability") { window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
                    AgentModelCatalogRuntime.shared.record([AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                    defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                    let created = try await connection.callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "create_lane", "model_id": "claudeCode:sonnet:high", "idempotency_key": "discovery-first-lane", "session_name": "Harmless created lane", "_rawJSON": true], timeoutSeconds: 10)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: created)
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, created.rawJSON)
                    let createdContent = try XCTUnwrap(result["content"] as? [[String: Any]])
                    let createdText = createdContent.compactMap { $0["text"] as? String }.joined()
                    let createdReceipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(createdText.utf8)) as? [String: Any])
                    XCTAssertEqual(createdReceipt["result"] as? String, "created", created.rawJSON)
                    XCTAssertEqual(createdReceipt["linked"] as? Bool, true, created.rawJSON)
                    let inventory = await authority.links(forObserver: observerID)
                    expectedTargetID = try XCTUnwrap(inventory.items.first?.targetSessionID)
                    XCTAssertNil(observer.oversight.overseerActivation, "Inbound creation needs no bootstrap")
                }
                let inventory = await authority.links(forObserver: observerID)
                let item = inventory.items.first { $0.targetSessionID == expectedTargetID }
                if let item, !inbound { grant = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation) }
                await fulfillment(of: [received], timeout: 2)
                XCTAssertFalse(frames.snapshot.isEmpty)
                let turnAtNotification = await provider.heldTurnSnapshot
                XCTAssertEqual(turnAtNotification, heldTurn, "Discovery must notify without interrupting, restarting, or completing the held turn")
                if activate {
                    let staleCatalogIsHeld = await catalogGate.isHeld
                    XCTAssertTrue(staleCatalogIsHeld, "The real notification must arrive before the older tools/list response is released")
                    let activationObservation = await manager.debugRunCatalogProjection(for: runID)
                    let activationProjection = try XCTUnwrap(activationObservation)
                    XCTAssertEqual(activationProjection.routeToken, route)
                    XCTAssertFalse(activationProjection.isReady, "Activation without links must not certify readiness")
                    XCTAssertNotNil(activationProjection.expectedSurface, "Repair needs the live expected fingerprint")
                    XCTAssertNotNil(activationProjection.returnedSurface, "Repair needs the last returned fingerprint")
                    XCTAssertNotEqual(activationProjection.expectedSurface, activationProjection.returnedSurface)
                    XCTAssertTrue(AgentSessionLinkCodexCatalogRepair.isStuckProjection(activationProjection))

                    await catalogGate.release()
                    let rejected = try await XCTUnwrap(delayedCatalog).value
                    try assertCatalogRetry(rejected)
                    let afterRejection = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(afterRejection, activationObservation, "A rejected list must preserve the exact activation projection")
                }
                let after = try await provider.listTools()
                let visibleElapsed = start.duration(to: clock.now)
                let turnAtVisibleCatalog = await provider.heldTurnSnapshot
                XCTAssertEqual(turnAtVisibleCatalog, heldTurn, "The refreshed catalog must be observable on the same uninterrupted provider turn")
                XCTAssertTrue(after.contains(MCPWindowToolName.agentSessionLink))
                XCTAssertTrue(after.contains(MCPWindowToolName.becomeOverseer), "Targeted bootstrap remains discoverable in the continuing flow")
                let afterDefinitions = try await provider.definitions(wireCaptureName: inbound ? "inbound-after" : (activate ? "activation-after" : "grant-after"))
                try DiscoveryArtifactCapture.write(afterDefinitions, name: inbound ? "inbound-after" : (activate ? "activation-after" : "grant-after"))
                let full = try XCTUnwrap(afterDefinitions.first { $0["name"] as? String == MCPWindowToolName.agentSessionLink })
                XCTAssertGreaterThan(DiscoveryArtifactCapture.operations(full).count, 4)
                if activate {
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty)
                    let stable = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(stable?.expectedSurface, stable?.returnedSurface)
                    XCTAssertEqual(stable?.hasAnyActiveLink, false)
                    XCTAssertEqual(stable?.isReady, false, "Activation is never prompt authority")
                    let frameCount = frames.snapshot.count
                    await manager.notifyToolListChangedForAgentSession(observerID)
                    _ = try await provider.listTools()
                    XCTAssertEqual(frames.snapshot.count, frameCount, "Stable full/no-link must not loop notices")

                    // Disabling MCP leaves activation and link membership unchanged. A full list
                    // shaped before disable must fail without publishing over the disabled projection.
                    let fullProjection = try XCTUnwrap(stable)
                    let fullSurface = try XCTUnwrap(fullProjection.expectedSurface)
                    let emptySurface = Data("[]".utf8)
                    let paused = expectation(description: "tools/list sampled activated full before global MCP disable")
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting {
                        paused.fulfill()
                        await disabledCatalogGate.hold()
                    }
                    delayedCatalog = Task { try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2) }
                    await fulfillment(of: [paused], timeout: 2)
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    catalogDisabledForTesting = true
                    await manager.setEnabled(false)
                    await manager.notifyToolListChangedForAgentSession(observerID)
                    let disabledObservation = await manager.debugRunCatalogProjection(for: runID)
                    let disabledProjection = try XCTUnwrap(disabledObservation)
                    XCTAssertGreaterThan(disabledProjection.projectionRevision, fullProjection.projectionRevision)
                    XCTAssertEqual(disabledProjection.expectedSurface, emptySurface)
                    XCTAssertEqual(disabledProjection.returnedSurface, fullSurface)
                    XCTAssertEqual(disabledProjection.hasAnyActiveLink, fullProjection.hasAnyActiveLink)
                    XCTAssertEqual(disabledProjection.hasActiveOutboundLink, fullProjection.hasActiveOutboundLink)
                    XCTAssertNotNil(observer.oversight.overseerActivation)
                    XCTAssertTrue(AgentSessionLinkCodexCatalogRepair.isStuckProjection(disabledProjection))
                    XCTAssertFalse(AgentSessionLinkCodexCatalogRepair.projectionResolvesCycle(disabledProjection))

                    XCTAssertEqual(disabledProjection.routeToken, route)
                    XCTAssertFalse(disabledProjection.isReady, "Activation still grants no prompt authority")
                    await disabledCatalogGate.release()
                    let rejected = try await XCTUnwrap(delayedCatalog).value
                    try assertCatalogRetry(rejected)
                    let afterRejection = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(afterRejection, disabledObservation, "A rejected list must preserve the exact disabled projection")

                    let emptyList = try await provider.listTools()
                    XCTAssertFalse(emptyList.contains(MCPWindowToolName.agentSessionLink))
                    XCTAssertFalse(emptyList.contains(MCPWindowToolName.becomeOverseer))
                    let freshObservation = await manager.debugRunCatalogProjection(for: runID)
                    let freshProjection = try XCTUnwrap(freshObservation)
                    XCTAssertEqual(freshProjection.expectedSurface, emptySurface)
                    XCTAssertEqual(freshProjection.returnedSurface, emptySurface)
                    XCTAssertEqual(freshProjection.hasAnyActiveLink, fullProjection.hasAnyActiveLink)
                    XCTAssertEqual(freshProjection.hasActiveOutboundLink, fullProjection.hasActiveOutboundLink)
                    XCTAssertFalse(freshProjection.isReady)
                    XCTAssertFalse(AgentSessionLinkCodexCatalogRepair.isStuckProjection(freshProjection))
                    XCTAssertTrue(AgentSessionLinkCodexCatalogRepair.projectionResolvesCycle(freshProjection))
                    XCTAssertNotNil(observer.oversight.overseerActivation)

                    await manager.setEnabled(true)
                    catalogDisabledForTesting = false
                    await manager.notifyToolListChangedForAgentSession(observerID)
                    let restored = try await provider.listTools()
                    XCTAssertTrue(restored.contains(MCPWindowToolName.agentSessionLink))
                    XCTAssertTrue(restored.contains(MCPWindowToolName.becomeOverseer), "Re-enabling oversight restores bootstrap too")
                }
                let response = try await provider.listLinks()
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let result = try XCTUnwrap(object["result"] as? [String: Any])
                // An activated Overseer with no links lists an empty inventory instead of an error.
                XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let text = content.compactMap { $0["text"] as? String }.joined()
                if activate {
                    let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    XCTAssertEqual((payload["items"] as? [[String: Any]])?.count, 0)
                }
                if !activate {
                    let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    let listed = try XCTUnwrap(payload["items"] as? [[String: Any]])
                    XCTAssertEqual(listed.count, 1)
                    XCTAssertEqual(listed.first?["session_id"] as? String, expectedTargetID.uuidString)
                    XCTAssertEqual(listed.first?["link_id"] as? String, item?.linkID.uuidString)
                    XCTAssertEqual(listed.first?["managed"] as? Bool, true)
                }
                if activate {
                    window.apiSettingsViewModel.isClaudeCodeConnected = true
                    try await AsyncTestWait.waitUntil("activated fixture destination availability") { window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
                    AgentModelCatalogRuntime.shared.record([AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                    defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                    let created = try await connection.callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "create_lane", "model_id": "claudeCode:sonnet:high", "idempotency_key": "activated-discovery-first-lane", "_rawJSON": true], timeoutSeconds: 10)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: created)
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, created.rawJSON)
                    let createdContent = try XCTUnwrap(result["content"] as? [[String: Any]])
                    let createdText = createdContent.compactMap { $0["text"] as? String }.joined()
                    let createdReceipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(createdText.utf8)) as? [String: Any])
                    XCTAssertEqual(createdReceipt["result"] as? String, "created", created.rawJSON)
                    XCTAssertEqual(createdReceipt["linked"] as? Bool, true, created.rawJSON)
                    let inventory = await authority.links(forObserver: observerID)
                    XCTAssertEqual(inventory.items.count, 1)
                    let link = try XCTUnwrap(inventory.items.first)
                    grant = .init(linkID: link.linkID, generation: link.generation)
                }
                let routeAfter = await manager.authoritativeRunCatalogRouteToken(runID: runID, windowID: runRouteID, tabID: observerTab)
                XCTAssertEqual(routeAfter, route)
                XCTAssertTrue(observer.claudeController === provider)
                XCTAssertEqual(observer.runID, runID)
                XCTAssertEqual(observer.runState, .running)
                let finalTurn = await provider.heldTurnSnapshot
                XCTAssertEqual(finalTurn, heldTurn, "No completion, interruption, restart, or controller replacement during discovery")
                XCTAssertNil(observer.parentSessionID)
                XCTAssertFalse(observer.isMCPOriginated)
                XCTAssertNil(observer.mcpControlContext)
                XCTAssertFalse(vm.isMCPControlled(tabID: observerTab))
                print("LIVE_OVERSEE_DISCOVERY scenario_to_visible=\(visibleElapsed) catalog_watchdog=2s notification_watchdog=2s held_turn_unchanged=\(finalTurn == heldTurn) connection=\(connection.connectionID) turn=\(turnID) notification=\(frames.snapshot)")
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

    enum DiscoveryArtifactCapture {
        static func operations(_ tool: [String: Any]) -> [String] {
            let schema = tool["inputSchema"] as? [String: Any]
            let properties = schema?["properties"] as? [String: Any]
            return (properties?["op"] as? [String: Any])?["enum"] as? [String] ?? []
        }

        static func write(_ tools: [[String: Any]], name: String) throws {
            guard let directory = DiscoveryArtifactConfiguration.directory else { return }
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let family = tools.filter { [MCPWindowToolName.agentSessionLink, MCPWindowToolName.becomeOverseer].contains($0["name"] as? String ?? "") }
            let data = try JSONSerialization.data(withJSONObject: family, options: [.sortedKeys, .withoutEscapingSlashes])
            try data.write(to: root.appendingPathComponent(name + ".json"))
        }
    }

    private actor DiscoveryCatalogGate {
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?
        var isHeld: Bool {
            continuation != nil && !released
        }

        func hold(onHeld: (@Sendable () -> Void)? = nil) async {
            guard !released else { return }
            await withCheckedContinuation {
                continuation = $0
                onHeld?()
            }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private enum DiscoveryFailure: Error {
        case overseeRefused
        case catalogRouteChanged
    }

    private final class DiscoveryNotificationFrames: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [String] = []
        var snapshot: [String] {
            lock.withLock { frames }
        }

        func captureListChanged(_ data: Data) -> Bool {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["method"] as? String == "notifications/tools/list_changed", object["id"] == nil
            else { return false }
            return lock.withLock {
                frames.append(String(decoding: data, as: UTF8.self))
                return frames.count == 1
            }
        }
    }

    /// A controllable provider with a held turn and its own real Agent MCP client; never launches a CLI.
    actor HeldDiscoveryProvider: NativeAgentRuntimeControlling, MCPRunRoutingCleanupRetaining {
        struct HeldTurnSnapshot: Equatable {
            let activeTurnID: UUID?
            let lifecycleRevision: Int
        }

        private var connection: PersistentMCPTestEndpoint?
        private var routingReceipts: [MCPRunRoutingCleanupReceipt] = []
        private(set) var activeTurnID: UUID?
        private var lifecycleRevision = 0
        var heldTurnSnapshot: HeldTurnSnapshot {
            .init(activeTurnID: activeTurnID, lifecycleRevision: lifecycleRevision)
        }

        private var configuration = SessionLinkNativeConfigurationFixture()
        private let eventPair = AsyncStream<NativeAgentRuntimeEvent>.makeStream()
        var hasActiveSession: Bool {
            connection != nil
        }

        var hasTurnInFlight: Bool {
            activeTurnID != nil
        }

        var events: AsyncStream<NativeAgentRuntimeEvent> {
            eventPair.stream
        }

        func attach(_ connection: PersistentMCPTestEndpoint) {
            self.connection = connection
        }

        func currentConnection() throws -> PersistentMCPTestEndpoint {
            try XCTUnwrap(connection)
        }

        func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
            guard connection != nil, receipt.routeOwner != nil, !receipt.isConsumed,
                  receipt.managerIdentity == ObjectIdentifier(ServerNetworkManager.shared) else { return false }
            if let initial = routingReceipts.first {
                guard initial.routeOwner === receipt.routeOwner, initial.runID == receipt.runID,
                      initial.routeID == receipt.routeID else { return false }
            }
            if !routingReceipts.contains(receipt) { routingReceipts.append(receipt) }
            return true
        }

        var currentRoutingReceipt: MCPRunRoutingCleanupReceipt? {
            routingReceipts.last.flatMap { $0.isConsumed ? nil : $0 }
        }

        func ensureEventsStreamReady() {}
        func resetEventsStreamForNewRun() {
            lifecycleRevision += 1
        }

        func startOrResume(existingSessionID _: String?, model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?, systemPromptOverride _: String?) async throws -> NativeAgentRuntimeSessionRef {
            lifecycleRevision += 1
            return currentSessionRef()
        }

        func currentSessionRef() -> NativeAgentRuntimeSessionRef {
            .init(sessionID: "held-discovery-provider")
        }

        func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
            _ = configuration.apply()
        }

        func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
            configuration.apply()
        }

        func sendUserMessage(_: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
            try configuration.validate(proof)
            return try await sendUserMessage("")
        }

        private var sendSuspension: (@Sendable () async -> Void)?

        func setSendSuspension(_ suspension: @escaping @Sendable () async -> Void) {
            sendSuspension = suspension
        }

        func sendUserMessage(_: String) async throws -> UUID {
            let id = UUID()
            lifecycleRevision += 1
            activeTurnID = id
            let suspension = sendSuspension
            sendSuspension = nil
            await suspension?()
            return id
        }

        func completeActiveTurn() {
            guard let id = activeTurnID else { return }
            activeTurnID = nil
            lifecycleRevision += 1
            eventPair.continuation.yield(.turnCompleted(turnID: id, status: .completed))
        }

        func listTools(retryRoute: AgentSessionLinkRunCatalogRouteToken? = nil) async throws -> Set<String> {
            try await Set(definitions(retryRoute: retryRoute).compactMap { $0["name"] as? String })
        }

        static func requestsCatalogRetry(_ response: PersistentMCPTestRPCResponse) throws -> Bool {
            let data = Data(response.rawJSON.utf8)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["result"] == nil, object["error"] != nil
            else { return false }
            let decoded = try JSONDecoder().decode(MCP.Response<ListTools>.self, from: data)
            guard decoded.id == .number(response.id), case let .failure(.internalError(detail)) = decoded.result else { return false }
            return detail == "Tool catalog not ready. Please retry."
        }

        private func requireCurrentRoute(_ route: AgentSessionLinkRunCatalogRouteToken, on endpoint: PersistentMCPTestEndpoint) async throws {
            guard route.connectionID == endpoint.connectionID,
                  await ServerNetworkManager.shared.authoritativeRunCatalogRouteToken(for: route.runID) == route,
                  connection === endpoint else { throw DiscoveryFailure.catalogRouteChanged }
            try Task.checkCancellation()
        }

        func definitions(wireCaptureName: String? = nil, retryRoute: AgentSessionLinkRunCatalogRouteToken? = nil) async throws -> [[String: Any]] {
            let connection = try XCTUnwrap(connection)
            var response = try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2)
            // Activation can invalidate a full catalog without changing the advertised tools.
            // Honor one explicit request to relist on the original route even without a list_changed.
            if let retryRoute, try Self.requestsCatalogRetry(response) {
                try await requireCurrentRoute(retryRoute, on: connection)
                response = try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2)
                try await requireCurrentRoute(retryRoute, on: connection)
            }
            if let name = wireCaptureName, let directory = DiscoveryArtifactConfiguration.directory {
                let root = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try Data(response.rawJSON.utf8).write(to: root.appendingPathComponent(name + "-wire.json"))
            }
            let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            return try XCTUnwrap(result["tools"] as? [[String: Any]])
        }

        func listLinks() async throws -> PersistentMCPTestRPCResponse {
            try await XCTUnwrap(connection).callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "list", "_rawJSON": true], timeoutSeconds: 2)
        }

        func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
            lifecycleRevision += 1
            return .noTurnInFlight
        }

        func shutdown() async {
            lifecycleRevision += 1
            activeTurnID = nil
            let previous = connection
            let receipts = routingReceipts
            connection = nil
            routingReceipts.removeAll()
            eventPair.continuation.finish()
            previous?.client.close()
            await previous?.connectionManager.stop()
            if let previous { await ServerNetworkManager.shared.debugRemoveConnection(previous.connectionID) }
            for receipt in receipts {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
        }

        func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
    }
#endif
