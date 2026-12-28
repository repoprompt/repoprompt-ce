import Foundation
import MCP
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    @MainActor
    final class IndependentHostSessionNamingTests: XCTestCase {
        func testIndependentAndPhysicalRoutesAdvertiseSetStatusParityWithoutWeakeningFilter() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(lease: lease)
                let manager = fixture.networkManager
                let runtime = AppDomainRuntimeComposition.shared.runtime
                let route = MCPHostRouteResources(
                    identity: MCPRouteIdentityAllocator.allocateHost(),
                    coordinator: runtime.routingCoordinator,
                    runtime: runtime
                )
                var endpoints: [PersistentMCPTestEndpoint] = []

                @MainActor
                func cleanup() async {
                    for endpoint in endpoints {
                        endpoint.client.close()
                        await endpoint.connectionManager.stop()
                        await manager.debugRemoveConnection(endpoint.connectionID)
                        await manager.debugClearPersistedRoutingState(for: endpoint.clientName)
                    }
                    await route.close()
                    await fixture.cleanup()
                }

                do {
                    try await route.registerHostCapabilities(
                        service: fixture.contextA.window.mcpServer.service,
                        workspaceID: fixture.contextA.workspaceID
                    )
                    let additionalTools = MCPDomainToolCatalog.toolNames(for: MCPClientToolPolicyCatalog.agentModeNativeGrantedCapabilities)

                    let physicalAgent = try await PersistentMCPTestEndpoint.make(
                        label: "parity-physical-agent",
                        networkManager: manager,
                        requiredToolNames: ["bind_context"]
                    )
                    endpoints.append(physicalAgent)
                    await manager.debugSetConnectionWindowForTesting(
                        connectionID: physicalAgent.connectionID,
                        windowID: fixture.contextA.window.windowID
                    )
                    await manager.debugSetAdditionalTools(
                        for: physicalAgent.connectionID,
                        additionalTools: additionalTools
                    )

                    let independentAgent = try await PersistentMCPTestEndpoint.make(
                        label: "parity-independent-agent",
                        networkManager: manager,
                        requiredToolNames: ["bind_context"]
                    )
                    endpoints.append(independentAgent)
                    await manager.debugSetConnectionWindowForTesting(
                        connectionID: independentAgent.connectionID,
                        windowID: route.identity.routeID
                    )
                    await manager.debugSetAdditionalTools(
                        for: independentAgent.connectionID,
                        additionalTools: additionalTools
                    )

                    let directClient = try await PersistentMCPTestEndpoint.make(
                        label: "parity-independent-direct",
                        networkManager: manager,
                        requiredToolNames: ["bind_context"]
                    )
                    endpoints.append(directClient)
                    await manager.debugSetConnectionWindowForTesting(
                        connectionID: directClient.connectionID,
                        windowID: route.identity.routeID
                    )

                    let physicalTools = try await Self.listTools(from: physicalAgent)
                    let independentTools = try await Self.listTools(from: independentAgent)
                    let directTools = try await Self.listTools(from: directClient)

                    let physicalSetStatus = try XCTUnwrap(physicalTools.first { ($0["name"] as? String) == MCPWindowToolName.setStatus })
                    let independentSetStatus = try XCTUnwrap(independentTools.first { ($0["name"] as? String) == MCPWindowToolName.setStatus })
                    XCTAssertNil(
                        directTools.first { ($0["name"] as? String) == MCPWindowToolName.setStatus },
                        "Direct clients must not see policy-gated set_status on the independent route"
                    )

                    let physicalProps = try XCTUnwrap((physicalSetStatus["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
                    let independentProps = try XCTUnwrap((independentSetStatus["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
                    XCTAssertEqual(Set(physicalProps.keys), Set(independentProps.keys))
                    XCTAssertNotNil(independentProps["session_name"])

                    let independentNames = Set(independentTools.compactMap { $0["name"] as? String })
                    XCTAssertTrue(
                        independentNames.isDisjoint(with: ["prompt", "oracle_send", "workspace_context", "share_thoughts"]),
                        "Enabling set_status on independent hosts must not weaken the route filter for unsupported window tools"
                    )

                    // Verify domain host policy directly: every profile granting statusPublication sees
                    // set_status on independentRouteToolSupport, while a route lacking set_status still hides it.
                    let domainHost = runtime.domainHost
                    let routeWithoutSetStatus = MCPRouteToolSupport.restricted(supportedToolNames: [MCPWindowToolName.readFile])
                    for profile in MCPClientToolPolicyProfile.allCases {
                        let classification = MCPClientToolPolicyCatalog.classification(for: profile)
                        let policy = MCPDomainClientPolicySnapshot(
                            restrictedToolNames: MCPDomainToolCatalog.toolNames(for: classification.restrictedCapabilities),
                            additionalToolNames: MCPDomainToolCatalog.toolNames(for: classification.grantedCapabilities),
                            role: classification.role,
                            allowsAgentExternalControlTools: classification.allowsAgentExternalControlTools
                        )
                        let independentCatalog = await domainHost.advertisedCatalog(.init(
                            isGloballyEnabled: true,
                            disabledToolNames: [],
                            policy: policy,
                            routeToolSupport: MCPIndependentHostCapabilities.independentRouteToolSupport
                        ))
                        let restrictedCatalog = await domainHost.advertisedCatalog(.init(
                            isGloballyEnabled: true,
                            disabledToolNames: [],
                            policy: policy,
                            routeToolSupport: routeWithoutSetStatus
                        ))
                        let expectsVisible = classification.grantedCapabilities.contains(.statusPublication)
                            && !classification.restrictedCapabilities.contains(.statusPublication)
                        XCTAssertEqual(
                            independentCatalog.definitions.contains { $0.name == MCPWindowToolName.setStatus },
                            expectsVisible,
                            "Unexpected set_status visibility for profile \(profile.rawValue)"
                        )
                        if expectsVisible {
                            XCTAssertEqual(
                                restrictedCatalog.hiddenReasonsByToolName[MCPWindowToolName.setStatus],
                                .unsupportedByRoute,
                                "Route filter must still hide set_status when unsupported by route (\(profile.rawValue))"
                            )
                        }
                    }
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }

        func testStartupInstructionsLeaveNamingToTheLiveTab() {
            XCTAssertFalse(AgentModePrompts.codexNativeDeveloperNote().contains("set_status"))
            for provider in [AgentProviderKind.claudeCode, .codexExec, .openCode, .antigravity] {
                for role: AgentModelCatalog.TaskLabelKind? in [nil, .engineer, .explore] {
                    XCTAssertFalse(SystemPromptService.agentModePrompt(agentKind: provider, taskLabelKind: role).contains("set_status"))
                }
            }
        }

        func testFirstSendCannotRewriteAWorkspaceThatNormalizedAwayAStash() async throws {
            var workspace = WorkspaceModel(name: "First send", repoPaths: [])
            let draft = ComposeTabState(id: UUID(), name: "T1")
            workspace.composeTabs = [draft]
            workspace.activeComposeTabID = draft.id
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspace.id).json")
            let preparation = WorkspaceFileDecodeCache.shared.documentPreparation
            let original = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: url)
            let ready = try await preparation.workspaceForAgentCreation(from: original)
            XCTAssertEqual(ready.composeTabs.map(\.id), [draft.id])

            workspace.stashedTabs = [StashedTab(tab: ComposeTabState(id: draft.id, name: "Keep this copy"))]
            let conflicting = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: url)
            let projected = try await preparation.sessionWorkspace(from: conflicting)
            XCTAssertTrue(projected.discardedOverlappingStashDuringDecode)
            XCTAssertTrue(projected.stashedTabs.isEmpty)
            do {
                _ = try await preparation.workspaceForAgentCreation(from: conflicting)
                XCTFail("A cached projection that hid a stashed tab must not seed a first-send write")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadCorruptFile)
            }
        }

        func testBindingAgentTabRunsOffMainPreservesOpaqueFieldsAndPropagatesLosslessVerdict() async throws {
            let tabID = UUID()
            let sessionID = UUID()
            var workspace = WorkspaceModel(name: "First send fast patch", repoPaths: [])
            var draft = ComposeTabState(id: tabID, name: "T1")
            draft.isForegroundAgentDraft = true
            workspace.composeTabs = [draft]
            workspace.activeComposeTabID = tabID
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspace.id).json")
            let preparation = WorkspaceFileDecodeCache.shared.documentPreparation
            let original = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: url)

            // App-encoded original is known lossless; bindingAgentTab should propagate that verdict
            // to the patched digest without triggering a lossy-decode scan.
            let lossyScansBefore = WorkspaceUnreadableDocumentBackup.lossyDecodeCountForTesting.withLock { $0 }
            let bound = try await preparation.bindingAgentTab(in: original, tabID: tabID, sessionID: sessionID)
            XCTAssertEqual(bound.metadata.contexts.first?.activeAgentSessionID, sessionID)
            XCTAssertFalse(WorkspaceUnreadableDocumentBackup.documentRequiresPreservation(bound.documentBytes))
            let lossyScansAfter = WorkspaceUnreadableDocumentBackup.lossyDecodeCountForTesting.withLock { $0 }
            XCTAssertEqual(lossyScansAfter, lossyScansBefore)

            // A document whose base is NOT known lossless must not be blindly marked lossless.
            let unknownBytes = try JSONSerialization.data(withJSONObject: [
                "id": workspace.id.uuidString,
                "name": "External",
                "composeTabs": [
                    ["id": tabID.uuidString, "name": "T1", "future": ["k": "v"] as [String: Any]],
                    ["id": UUID().uuidString, "name": 12345] as [String: Any]
                ]
            ])
            let unknownBase = try DomainWorkspaceDocument.decode(documentBytes: unknownBytes, fileURL: url)
            let patchedUnknown = try await preparation.bindingAgentTab(
                in: unknownBase, tabID: tabID, sessionID: UUID()
            )
            XCTAssertTrue(WorkspaceUnreadableDocumentBackup.documentRequiresPreservation(patchedUnknown.documentBytes))
        }

        func testTitlePreparationReusesTheCapturedWorkspaceAndRejectsStaleBindings() async throws {
            let sessionID = UUID()
            let tab = ComposeTabState(id: UUID(), name: "T7", activeAgentSessionID: sessionID)
            var workspace = WorkspaceModel(name: "Title preparation", repoPaths: [])
            workspace.composeTabs = [tab] + (0 ..< 128).map { ComposeTabState(id: UUID(), name: "Tab \($0)") }
            workspace.activeComposeTabID = tab.id
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(workspace.id).json")
            let document = try DomainWorkspaceAuthorityClient.document(for: workspace, fileURL: url)
            let cache = WorkspaceFileDecodeCache.shared
            let preparation = cache.documentPreparation
            _ = try await preparation.sessionWorkspace(from: document)
            let before = cache.digestDecodeStatsForTesting()
            let update = try await preparation.namingDefaultAgentTab("New title", in: document, tabID: tab.id, sessionID: sessionID)
            let renamed = try XCTUnwrap(update)
            XCTAssertGreaterThan(cache.digestDecodeStatsForTesting().hits, before.hits)
            XCTAssertEqual(renamed.metadata.contexts.first?.name, "New title")
            let second = try await preparation.namingDefaultAgentTab("Overwrite", in: renamed, tabID: tab.id, sessionID: sessionID)
            XCTAssertNil(second)
            do {
                _ = try await preparation.namingDefaultAgentTab("Wrong", in: document, tabID: tab.id, sessionID: UUID())
                XCTFail("A different session cannot rename this tab")
            } catch let error as DomainWorkspaceDocumentError {
                XCTAssertEqual(error, .invalidContext(tab.id))
            }
        }

        func testIndependentHostSetStatusNamesDefaultTabOnceAndPreservesCustomTitles() async throws {
            try await checkNaming(for: .claudeCode, dispatch: .claudeNativeSend(UUID()))
            try await checkNaming(for: .codexExec, dispatch: .codexNativeSend(UUID()))
            try await checkNaming(for: .openCode, dispatch: .acpPromptTurn(runAttemptID: UUID()))
            try await checkNaming(for: .antigravity, dispatch: .acpPromptTurn(runAttemptID: UUID()))
        }

        private func checkNaming(for provider: AgentProviderKind, dispatch: AgentSessionLinkPromptDispatchID) async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                let manager = ServerNetworkManager.shared
                let runtime = AppDomainRuntimeComposition.shared.runtime
                let window = WindowState(domainRuntime: runtime)
                WindowStatesManager.shared.registerWindowState(window)
                let registration = try await AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService)
                await window.workspaceManager.awaitInitialized()

                let defaultTabSessionID = UUID()
                let customTabSessionID = UUID()
                let defaultTab = ComposeTabState(id: UUID(), name: "T103", activeAgentSessionID: defaultTabSessionID)
                let customTab = ComposeTabState(id: UUID(), name: "Manual Title", activeAgentSessionID: customTabSessionID)
                var workspace = WorkspaceModel(name: "Independent SetStatus Fixture", repoPaths: [])
                workspace.composeTabs = [defaultTab, customTab]
                workspace.activeComposeTabID = defaultTab.id

                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: window.windowID)
                let fileURL = window.workspaceManager.workspaceFileURL(for: workspace)
                var endpoints: [PersistentMCPTestEndpoint] = []
                var policies: [MCPRunRoutingCleanupReceipt] = []
                var attempts: [(AgentTabSession, AgentRunOwnership)] = []
                var createdWorkspace = false

                @MainActor
                func cleanup() async {
                    await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    for endpoint in endpoints {
                        endpoint.client.close()
                        await endpoint.connectionManager.stop()
                        await manager.debugRemoveConnection(endpoint.connectionID)
                        await manager.debugClearPersistedRoutingState(for: endpoint.clientName)
                    }
                    for policy in policies {
                        await manager.cleanupRunRoutingState(ownedBy: policy)
                    }
                    for (session, attempt) in attempts {
                        _ = session.endRunAttempt(ifCurrent: attempt, source: "independent set_status test cleanup")
                    }
                    await window.agentModeViewModel.test_retireAndCancelFixture()
                    await window.tearDown()
                    WindowStatesManager.shared.unregisterWindowState(window)
                    if createdWorkspace {
                        _ = await authority.delete(workspaceID: workspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                        let dir = fileURL.deletingLastPathComponent()
                        if FileManager.default.fileExists(atPath: dir.path) {
                            try? FileManager.default.removeItem(at: dir)
                        }
                    }
                    await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                }

                do {
                    let created = try await authority.create(workspace, fileURL: fileURL)
                    XCTAssertEqual(created.disposition, .applied)
                    createdWorkspace = true

                    for tab in workspace.composeTabs {
                        let persisted = try AgentSession(
                            id: XCTUnwrap(tab.activeAgentSessionID),
                            workspaceID: workspace.id,
                            composeTabID: tab.id,
                            name: tab.name,
                            agentKind: provider.rawValue
                        )
                        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
                    }

                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                    let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                    XCTAssertTrue(switched.didSwitch)

                    let vm = window.agentModeViewModel
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)

                    let defaultSession = await vm.ensureSessionReady(tabID: defaultTab.id, reconnectActiveProviders: false)
                    let customSession = await vm.ensureSessionReady(tabID: customTab.id, reconnectActiveProviders: false)
                    XCTAssertTrue(defaultSession.permitsBoundOperationAndSave)
                    XCTAssertTrue(customSession.permitsBoundOperationAndSave)

                    let host = vm.runtimeHost
                    XCTAssertNotEqual(host.routeID, window.windowID)
                    await manager.setEnabled(true)

                    @MainActor
                    func connectAgent(for session: AgentTabSession, label: String) async throws -> PersistentMCPTestEndpoint {
                        let runID = UUID()
                        session.installRunID(runID)
                        attempts.append((session, session.beginRunAttempt(source: label)))
                        let clientName = "\(label)-\(UUID().uuidString)"
                        let rawPolicy = await manager.installClientConnectionPolicy(
                            for: clientName,
                            windowID: host.routeID,
                            restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                            oneShot: true,
                            reason: label,
                            ttl: 60,
                            tabID: session.tabID,
                            runID: runID,
                            additionalTools: AgentModeMCPPolicyInstaller.additionalTools(for: provider),
                            purpose: .agentModeRun,
                            taskLabelKind: .engineer,
                            allowsAgentExternalControlTools: false,
                            routingOwner: host.route,
                            originatingContextSource: host.originatingContextSource
                        )
                        let policy = try XCTUnwrap(rawPolicy)
                        policies.append(policy)
                        let endpoint = try await PersistentMCPTestEndpoint.make(
                            label: label,
                            networkManager: manager,
                            clientName: clientName,
                            requiredToolNames: [MCPWindowToolName.setStatus]
                        )
                        endpoints.append(endpoint)
                        return endpoint
                    }

                    let links = try XCTUnwrap(host.scope.linkExecution)
                    let input = AgentMessage(systemPrompt: "system", userMessage: "Investigate logs", resumeSessionID: "thread")
                    let proof = await links.agentSessionLinkProveProviderInput(for: defaultSession, claim: nil)
                    @MainActor
                    func outbound(_ session: AgentTabSession, _ id: AgentSessionLinkPromptDispatchID) -> AgentMessage {
                        links.agentSessionLinkHandoffProviderInput(for: session, dispatchID: id, claim: nil, proof: proof).message(input)
                    }
                    XCTAssertEqual(defaultSession.selectedAgent, provider)
                    XCTAssertEqual(outbound(defaultSession, dispatch), input, "No catalog yet")
                    let defaultEndpoint = try await connectAgent(for: defaultSession, label: "default-tab-agent")
                    let customEndpoint = try await connectAgent(for: customSession, label: "custom-tab-agent")
                    let observer = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: defaultTab.id))
                    try await AsyncTestWait.waitUntil("\(provider) returned its tool list") {
                        links.agentSessionLinkRunCatalogProjectionByEndpoint[observer]?.returnedCatalog?[MCPWindowToolName.setStatus] != nil
                    }
                    var expected = input
                    expected.userMessage = input.userMessage + "\n\nGive tab “T103” a short task title with `set_status(session_name)`."
                    XCTAssertEqual(outbound(defaultSession, dispatch), expected, "\(provider)")
                    XCTAssertEqual(outbound(defaultSession, .autoWake(wakeID: UUID())), input)
                    XCTAssertEqual(outbound(defaultSession, .waitingContinuation(waitID: UUID())), input)
                    XCTAssertEqual(outbound(customSession, dispatch), input)
                    if provider == .claudeCode {
                        let released = links.agentSessionLinkHandoffProviderInput(for: defaultSession, dispatchID: dispatch, claim: nil, proof: proof)
                        let cue = try XCTUnwrap(released.tabNamingCue)
                        for text in ["/compact", "/compact keep these notes", "  /compact\nsave context"] {
                            XCTAssertEqual(AgentSessionProviderInputRuntime.claudePrompt(text, released: released), text)
                        }
                        for text in ["/skill:compact", "/init", "Explain /compact"] {
                            XCTAssertEqual(AgentSessionProviderInputRuntime.claudePrompt(text, released: released), text + "\n\n" + cue)
                        }
                    }
                    // Periodic wakes reach the provider with an ordinary transport ID.
                    defaultSession.oversight.pendingAutoWake = .init(
                        wakeID: UUID(), observerEndpoint: observer, queueEpoch: nil, queueRevision: 0,
                        wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
                        physicalOutcome: .notAttempted, phase: .dispatching, task: nil
                    )
                    XCTAssertEqual(outbound(defaultSession, dispatch), input)
                    defaultSession.oversight.pendingAutoWake = nil

                    if provider == .openCode || provider == .codexExec {
                        @MainActor @Sendable
                        func withdrawOffer() async throws {
                            await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in tools.filter { $0.name != MCPWindowToolName.setStatus } }
                            _ = try await Self.listTools(from: defaultEndpoint)
                            try await AsyncTestWait.waitUntil("The returned catalog withdrew set_status") {
                                guard let tools = links.agentSessionLinkRunCatalogProjectionByEndpoint[observer]?.returnedCatalog else { return false }
                                return tools[MCPWindowToolName.setStatus] == nil
                            }
                        }
                        if provider == .codexExec {
                            try await assertCodexRetryWithoutClaim(
                                session: defaultSession, links: links, dispatchID: dispatch, text: input.userMessage,
                                namedText: expected.userMessage, withdrawOffer: withdrawOffer
                            )
                        } else {
                            try await withdrawOffer()
                        }
                        XCTAssertEqual(outbound(defaultSession, dispatch), input)
                        await manager.debugSetReturnedCatalogToolsForTesting(nil)
                        _ = try await Self.listTools(from: defaultEndpoint)
                        try await AsyncTestWait.waitUntil("The returned catalog restored set_status") {
                            outbound(defaultSession, dispatch) == expected
                        }
                    }

                    // 1. Blank session_name does not modify default title.
                    let blankReply = try await Self.callSetStatus(on: defaultEndpoint, arguments: ["session_name": "   "])
                    XCTAssertEqual(blankReply["ok"] as? Bool, true)
                    XCTAssertEqual(blankReply["context_id"] as? String, defaultTab.id.uuidString)
                    XCTAssertEqual(blankReply["session_name_applied"] as? Bool, false)
                    XCTAssertNil(blankReply["session_name"])
                    let nameAfterBlank = try await Self.canonicalTabName(tabID: defaultTab.id, in: workspace.id, authority: authority)
                    XCTAssertEqual(nameAfterBlank, "T103")

                    // 2. First descriptive set_status call renames default T103 tab and normalizes whitespace.
                    let firstReply = try await Self.callSetStatus(on: defaultEndpoint, arguments: ["session_name": "  Fix   independent\nhost naming  "])
                    XCTAssertEqual(firstReply["ok"] as? Bool, true)
                    XCTAssertEqual(firstReply["context_id"] as? String, defaultTab.id.uuidString)
                    XCTAssertEqual(firstReply["session_name_applied"] as? Bool, true)
                    XCTAssertEqual(firstReply["session_name"] as? String, "Fix independent host naming")
                    let nameAfterFirst = try await Self.canonicalTabName(tabID: defaultTab.id, in: workspace.id, authority: authority)
                    XCTAssertEqual(nameAfterFirst, "Fix independent host naming")
                    XCTAssertEqual(outbound(defaultSession, dispatch), input, "A renamed tab adds zero bytes")
                    if provider == .codexExec {
                        var claim: AgentSessionLinkOutboundPromptClaim?
                        let retry = try AgentSessionProviderInputRuntime.codexStartRetryText(
                            input.userMessage, session: defaultSession, dispatchID: .codexFallback(queueID: UUID()),
                            links: links, claim: &claim, proof: proof, disclosedLocalInputs: false
                        )
                        XCTAssertEqual(retry, input.userMessage)
                    }
                    let defaultLinkEndpoint = try XCTUnwrap(
                        host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: defaultTab.id)
                    )
                    XCTAssertEqual(
                        host.workspaceActivation?.executionSessionTitle(for: defaultLinkEndpoint),
                        "Fix independent host naming"
                    )
                    try await AsyncTestWait.waitUntil("presented compose tab reflects canonical rename") {
                        window.promptManager.currentComposeTabs.first(where: { $0.id == defaultTab.id })?.name == "Fix independent host naming"
                    }

                    // 3. Subsequent transient set_status call does NOT overwrite the assigned title.
                    let secondReply = try await Self.callSetStatus(on: defaultEndpoint, arguments: ["session_name": "working on logs"])
                    XCTAssertEqual(secondReply["ok"] as? Bool, true)
                    XCTAssertEqual(secondReply["context_id"] as? String, defaultTab.id.uuidString)
                    XCTAssertEqual(secondReply["session_name_applied"] as? Bool, false)
                    XCTAssertNil(secondReply["session_name"])
                    let nameAfterSecond = try await Self.canonicalTabName(tabID: defaultTab.id, in: workspace.id, authority: authority)
                    XCTAssertEqual(nameAfterSecond, "Fix independent host naming")

                    // 4. Manual/custom tab title is never overwritten by set_status.
                    let customReply = try await Self.callSetStatus(on: customEndpoint, arguments: ["session_name": "working on logs"])
                    XCTAssertEqual(customReply["ok"] as? Bool, true)
                    XCTAssertEqual(customReply["context_id"] as? String, customTab.id.uuidString)
                    XCTAssertEqual(customReply["session_name_applied"] as? Bool, false)
                    XCTAssertNil(customReply["session_name"])
                    let customNameAfter = try await Self.canonicalTabName(tabID: customTab.id, in: workspace.id, authority: authority)
                    XCTAssertEqual(customNameAfter, "Manual Title")
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }

        private func assertCodexRetryWithoutClaim(
            session: AgentTabSession, links: AgentSessionLinkExecutionRuntime, dispatchID: AgentSessionLinkPromptDispatchID,
            text: String, namedText: String, withdrawOffer: @escaping @MainActor @Sendable () async throws -> Void
        ) async throws {
            let proof = await links.agentSessionLinkProveProviderInput(for: session, claim: nil)
            let released = links.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatchID, claim: nil, proof: proof)
            var claim = released.claim
            XCTAssertNil(claim)
            let writes = OSAllocatedUnfairLock(initialState: [String]())
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: UUID(), tabID: session.tabID, windowID: 1, workspacePaths: .uniform(nil),
                options: .agentModeDefault(approvalPolicyProvider: { .onRequest }, sandboxModeProvider: { .readOnly }, approvalReviewerProvider: { .user }),
                requestExecutor: { method, params, _ in
                    XCTAssertEqual(method, "turn/start")
                    let input = try XCTUnwrap(params?["input"] as? [[String: Any]])
                    let sent = try XCTUnwrap(input.first?["text"] as? String)
                    let first = writes.withLock {
                        $0.append(sent)
                        return $0.count == 1
                    }
                    if first {
                        try await withdrawOffer()
                        throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown variant on-request"])
                    }
                    return ["turn": ["id": "accepted"]]
                }
            )
            controller.test_installThreadState(threadID: "synthetic")
            let endpoint: any CodexSessionControlling = controller
            _ = try await endpoint.startUserTurnWithPreparedPermissions(
                text: released.text(text), attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil, isolation: #isolation
            ) {
                try AgentSessionProviderInputRuntime.codexStartRetryText(
                    text, session: session, dispatchID: dispatchID, links: links, claim: &claim,
                    proof: proof, disclosedLocalInputs: released.disclosedLocalInputs
                )
            }
            XCTAssertEqual(writes.withLock { $0 }, [namedText, text])
        }

        func testLegacySetStatusEnforcesDefaultNameGuardWhileManualRenameRemainsUnconditional() async throws {
            let window = WindowState(automaticProviderModelDiscoveryEnabled: false)
            await window.workspaceManager.awaitInitialized()
            let defaultSessionID = UUID()
            let tab = ComposeTabState(id: UUID(), name: "T5", activeAgentSessionID: defaultSessionID)
            var workspace = WorkspaceModel(name: "Legacy Rename Guard", repoPaths: [])
            workspace.composeTabs = [tab]
            workspace.activeComposeTabID = tab.id
            window.workspaceManager.workspaces.append(workspace)
            let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
            XCTAssertTrue(switched.didSwitch)
            window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)

            let vm = window.agentModeViewModel
            let session = await vm.ensureSessionReady(tabID: tab.id, reconnectActiveProviders: false)
            addTeardownBlock { @MainActor in
                await vm.test_retireAndCancelFixture()
                await window.tearDown()
            }

            let activeSessionID = try XCTUnwrap(session.activeAgentSessionID)
            let target = AgentSessionLifecycleAuthority.MutationTarget(
                tabID: tab.id,
                identity: vm.agentSessionLifecycleIdentity(tabID: tab.id, expectedSessionID: activeSessionID)
            )

            let appliedFirst = try vm.renameSession(target: target, to: "Initial Descriptive Name", onlyIfDefaultName: true)
            XCTAssertTrue(appliedFirst)
            XCTAssertEqual(window.workspaceManager.composeTab(with: tab.id)?.name, "Initial Descriptive Name")

            let appliedSecond = try vm.renameSession(target: target, to: "working on logs", onlyIfDefaultName: true)
            XCTAssertFalse(appliedSecond)
            XCTAssertEqual(window.workspaceManager.composeTab(with: tab.id)?.name, "Initial Descriptive Name")

            vm.renameSession(tabID: tab.id, to: "User Manual Override")
            XCTAssertEqual(window.workspaceManager.composeTab(with: tab.id)?.name, "User Manual Override")

            let appliedAfterManual = try vm.renameSession(target: target, to: "Another transient update", onlyIfDefaultName: true)
            XCTAssertFalse(appliedAfterManual)
            XCTAssertEqual(window.workspaceManager.composeTab(with: tab.id)?.name, "User Manual Override")
        }

        func testPhysicalStatusCannotFollowAnUnboundTabAcrossWorkspacesOrBindings() async throws {
            let window = WindowState(automaticProviderModelDiscoveryEnabled: false)
            let manager = window.workspaceManager
            await manager.awaitInitialized()
            WindowStatesManager.shared.registerWindowState(window)
            addTeardownBlock { @MainActor in
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
            }

            let tab = ComposeTabState(id: UUID(), name: "T1")
            var source = WorkspaceModel(name: "Original", repoPaths: [])
            source.isEphemeral = true
            source.composeTabs = [tab]
            source.activeComposeTabID = tab.id
            var other = WorkspaceModel(name: "Different workspace", repoPaths: [])
            other.isEphemeral = true
            other.composeTabs = [ComposeTabState(id: tab.id, name: "Custom name")]
            other.activeComposeTabID = tab.id
            manager.workspaces.append(contentsOf: [source, other])
            manager.activeWorkspace = source
            let vm = window.agentModeViewModel
            let server = window.mcpServer
            let connectionID = UUID()
            let bindings = server.routeResources.runRouteBindings
            defer { bindings.tabContextByConnectionID.removeValue(forKey: connectionID) }

            @MainActor
            func resolve(_ workspaceID: UUID?) async throws -> AgentSessionLifecycleAuthority.MutationTarget {
                bindings.tabContextByConnectionID[connectionID] = MCPTabContextSnapshot(
                    tabID: tab.id, windowID: window.windowID, workspaceID: workspaceID,
                    promptText: "", selection: .init(), selectedMetaPromptIDs: [],
                    tabName: tab.name, runID: nil, explicitlyBound: true
                )
                return try await server.resolveAgentSessionLifecycleMutationTarget(
                    route: server.routeResources, args: [:], connectionID: connectionID, intent: .setStatus
                )
            }

            let original = try await resolve(source.id)
            XCTAssertNil(original.identity)
            XCTAssertEqual(original.workspaceID, source.id)
            for invalidWorkspaceID in [nil, other.id] {
                do {
                    _ = try await resolve(invalidWorkspaceID)
                    XCTFail("Accepted a missing or stale bound workspace")
                } catch MCPError.invalidParams {}
            }

            manager.activeWorkspace = other
            let current = try vm.resolveAgentSessionLifecycleMutationTarget(tabID: tab.id, expectedSessionID: nil, intent: .setStatus)
            XCTAssertFalse(try vm.renameSession(target: current, to: "Transient", onlyIfDefaultName: true))
            XCTAssertEqual(manager.activeWorkspace?.composeTabs.first?.name, "Custom name")

            let otherIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == other.id })
            manager.workspaces[otherIndex].composeTabs[0].name = "T2"
            XCTAssertFalse(try vm.renameSession(target: original, to: "Wrong workspace", onlyIfDefaultName: true))
            XCTAssertEqual(manager.activeWorkspace?.composeTabs.first?.name, "T2")
            manager.workspaces[otherIndex].composeTabs[0].activeAgentSessionID = UUID()
            XCTAssertFalse(try vm.renameSession(target: current, to: "Wrong session", onlyIfDefaultName: true))
            XCTAssertEqual(manager.activeWorkspace?.composeTabs.first?.name, "T2")

            manager.activeWorkspace = source
            XCTAssertTrue(try vm.renameSession(target: original, to: "First title", onlyIfDefaultName: true))
            XCTAssertEqual(manager.activeWorkspace?.composeTabs.first?.name, "First title")
        }

        func testEmptyTabReuseAppliesSessionNameOnlyToDefaultNamedTabsAndRestoresOnDiscard() async throws {
            XCTAssertTrue(ComposeTabState.isDefaultName("T1"))
            XCTAssertTrue(ComposeTabState.isDefaultName("t103"))
            XCTAssertTrue(ComposeTabState.isDefaultName("New Chat"))
            XCTAssertTrue(ComposeTabState.isDefaultName("Agent Session"))
            XCTAssertTrue(ComposeTabState.isDefaultName("New Session"))
            XCTAssertFalse(ComposeTabState.isDefaultName("Existing empty tab"))
            XCTAssertFalse(ComposeTabState.isDefaultName("Fix tab naming"))

            let defaultEmptyTab: ComposeTabState = {
                var tab = ComposeTabState(id: UUID(), name: "T4", promptText: "Draft on T4")
                tab.isForegroundAgentDraft = true
                tab.isPinned = true
                return tab
            }()
            let customEmptyTab = ComposeTabState(id: UUID(), name: "Existing empty tab", promptText: "Custom draft")
            let workspace = WorkspaceModel(
                name: "Empty Tab Reuse Naming",
                repoPaths: [],
                composeTabs: [defaultEmptyTab, customEmptyTab],
                activeComposeTabID: defaultEmptyTab.id
            )

            // Unit check on WorkspaceAgentFreshAdmission.prepare
            if case let .ready(preparedDefault, _) = WorkspaceAgentFreshAdmission.prepare(
                workspace: workspace,
                sessionID: UUID(),
                bindingEmptyTabID: defaultEmptyTab.id,
                bindingEmptyTabName: "  Investigate   tab\nnaming  ",
                makeTab: { XCTFail("makeTab should not run when binding an empty tab")
                    return nil
                }
            ) {
                XCTAssertEqual(preparedDefault.name, "Investigate tab naming")
            } else {
                XCTFail("Expected ready preparation for default-named empty tab")
            }

            if case let .ready(preparedCustom, _) = WorkspaceAgentFreshAdmission.prepare(
                workspace: workspace,
                sessionID: UUID(),
                bindingEmptyTabID: customEmptyTab.id,
                bindingEmptyTabName: "Do not overwrite",
                makeTab: { XCTFail("makeTab should not run when binding an empty tab")
                    return nil
                }
            ) {
                XCTAssertEqual(preparedCustom.name, "Existing empty tab")
            } else {
                XCTFail("Expected ready preparation for custom-named empty tab")
            }

            // Full canonical publish + discard cycle against a real DomainWorkspaceStore.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let fileURL = directory.appendingPathComponent("workspace.json")
            let domainRuntime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "empty-tab-reuse-naming-\(UUID().uuidString)",
                storageDirectory: directory.appendingPathComponent("state", isDirectory: true),
                workspaceStorageDirectory: directory,
                eventDirectory: directory.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: directory.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await domainRuntime.start()
            let authority = DomainWorkspaceAuthorityClient(store: domainRuntime.workspaceStore, windowID: 1)
            let created = try await authority.create(workspace, fileURL: fileURL)
            XCTAssertEqual(created.disposition, .applied)

            // 1. Default-named empty tab receives session_name on publish, and restores "T4" on discard.
            let defaultSessionID = UUID()
            let defaultAdmission = WorkspaceAgentCanonicalFreshAdmission(
                authority: authority,
                connectionID: UUID(),
                bindingEmptyTabID: defaultEmptyTab.id,
                bindingEmptyTabName: "  Investigate   tab\nnaming  "
            )
            let defaultResult = try await defaultAdmission.publish(
                workspaceID: workspace.id,
                sessionID: defaultSessionID,
                adapters: .init(
                    makeTab: { _ in XCTFail("makeTab should not run for empty tab reuse")
                        return nil
                    },
                    prepareWriter: { $0.id == defaultEmptyTab.id && $0.name == "Investigate tab naming" },
                    ownsWriter: { true },
                    validateSource: { true },
                    sourceIsCurrent: { true }
                )
            )
            guard case let .created(publishedDefault, _, defaultClaim) = defaultResult else {
                return XCTFail("Expected created result for default-named empty tab, got \(defaultResult)")
            }
            XCTAssertEqual(publishedDefault.name, "Investigate tab naming")
            let publishedDefaultCanonicalName = try await Self.canonicalTabName(tabID: defaultEmptyTab.id, in: workspace.id, authority: authority)
            XCTAssertEqual(publishedDefaultCanonicalName, "Investigate tab naming")

            let defaultDiscard = await defaultAdmission.discard(defaultClaim, ownsWriter: { true })
            if case .recovered = defaultDiscard {
                // Expected: binding cleared and default tab name restored.
            } else {
                XCTFail("Expected .recovered discard outcome, got \(defaultDiscard)")
            }
            let afterDefaultDiscard = try await Self.canonicalTab(tabID: defaultEmptyTab.id, in: workspace.id, authority: authority)
            XCTAssertNil(afterDefaultDiscard.activeAgentSessionID)
            XCTAssertEqual(afterDefaultDiscard.name, "T4")
            XCTAssertTrue(afterDefaultDiscard.isForegroundAgentDraft)
            XCTAssertTrue(afterDefaultDiscard.isPinned)

            // 2. Custom-named empty tab keeps its existing title on publish and discard.
            let customSessionID = UUID()
            let customAdmission = WorkspaceAgentCanonicalFreshAdmission(
                authority: authority,
                connectionID: UUID(),
                bindingEmptyTabID: customEmptyTab.id,
                bindingEmptyTabName: "Do not overwrite"
            )
            let customResult = try await customAdmission.publish(
                workspaceID: workspace.id,
                sessionID: customSessionID,
                adapters: .init(
                    makeTab: { _ in XCTFail("makeTab should not run for empty tab reuse")
                        return nil
                    },
                    prepareWriter: { $0.id == customEmptyTab.id && $0.name == "Existing empty tab" },
                    ownsWriter: { true },
                    validateSource: { true },
                    sourceIsCurrent: { true }
                )
            )
            guard case let .created(publishedCustom, _, customClaim) = customResult else {
                return XCTFail("Expected created result for custom-named empty tab, got \(customResult)")
            }
            XCTAssertEqual(publishedCustom.name, "Existing empty tab")
            let publishedCustomCanonicalName = try await Self.canonicalTabName(tabID: customEmptyTab.id, in: workspace.id, authority: authority)
            XCTAssertEqual(publishedCustomCanonicalName, "Existing empty tab")
            _ = await customAdmission.discard(customClaim, ownsWriter: { true })
            let afterCustomDiscard = try await Self.canonicalTab(tabID: customEmptyTab.id, in: workspace.id, authority: authority)
            XCTAssertNil(afterCustomDiscard.activeAgentSessionID)
            XCTAssertFalse(afterCustomDiscard.isForegroundAgentDraft)
            XCTAssertEqual(afterCustomDiscard.name, "Existing empty tab")
        }

        private static func listTools(from endpoint: PersistentMCPTestEndpoint) async throws -> [[String: Any]] {
            let response = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
            let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
            return try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        }

        private static func callSetStatus(
            on endpoint: PersistentMCPTestEndpoint,
            arguments: [String: Any]
        ) async throws -> [String: Any] {
            let response = try await endpoint.client.request(
                method: "tools/call",
                params: ["name": MCPWindowToolName.setStatus, "arguments": arguments],
                timeoutSeconds: 5
            )
            let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
            let result = try XCTUnwrap(object["result"] as? [String: Any], "Expected result in \(object)")
            XCTAssertNotEqual(result["isError"] as? Bool, true, "Unexpected tool error: \(result)")
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let rawText = try XCTUnwrap(content.first?["text"] as? String)
            let stripped = rawText
                .replacingOccurrences(of: #"^```json\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)
            let data = try XCTUnwrap(stripped.data(using: .utf8))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        private static func canonicalTab(
            tabID: UUID,
            in workspaceID: UUID,
            authority: DomainWorkspaceAuthorityClient
        ) async throws -> ComposeTabState {
            let rawSnapshot = await authority.canonicalWorkspaceSnapshot(workspaceID)
            let snapshot = try XCTUnwrap(rawSnapshot)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            return try XCTUnwrap(workspace.composeTabs.first { $0.id == tabID })
        }

        private static func canonicalTabName(
            tabID: UUID,
            in workspaceID: UUID,
            authority: DomainWorkspaceAuthorityClient
        ) async throws -> String {
            try await canonicalTab(tabID: tabID, in: workspaceID, authority: authority).name
        }
    }

    /// A host-side context commit (context_builder discovery) writes the live session's tab
    /// straight to the canonical store. The presenting window must adopt that content instead of
    /// treating it as damage, restoring its stale payload (`stale_projection_reconciled`) and
    /// saving it back over the commit, which advanced the context revision under a review-mode
    /// context_builder run (`superseded`).
    @MainActor
    final class IndependentHostContextCommitProjectionTests: XCTestCase {
        func testHostContextCommitSurvivesOwningWindowProjectionAndSave() async throws {
            try await verifyProjection(.discovery)
        }

        func testSelectionOnlyCommitPreservesEditsMadeDuringPersistence() async throws {
            try await verifyProjection(.selectionWhileEditing)
        }

        func testDiscoveryPreservesAChangedEditorWhileAdoptingItsSelection() async throws {
            try await verifyProjection(.discoveryWhileEditing)
        }

        func testOverlappingSelectionCannotEraseThePendingDiscoveryCommit() async throws {
            try await verifyProjection(.overlap)
        }

        private enum Update {
            case discovery, selectionWhileEditing, discoveryWhileEditing, overlap
        }

        private func verifyProjection(_ update: Update) async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                let runtime = AppDomainRuntimeComposition.shared.runtime
                let window = WindowState(domainRuntime: runtime)
                WindowStatesManager.shared.registerWindowState(window)
                let registration = try await AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService)
                await window.workspaceManager.awaitInitialized()

                let sessionID = UUID()
                var tab = ComposeTabState(id: UUID(), name: "Review PR", activeAgentSessionID: sessionID)
                tab.promptText = "Prompt before discovery"
                var workspace = WorkspaceModel(name: "Host Context Commit Projection", repoPaths: [])
                workspace.composeTabs = [tab]
                workspace.activeComposeTabID = tab.id

                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: window.windowID)
                let fileURL = window.workspaceManager.workspaceFileURL(for: workspace)
                var attempts: [(AgentTabSession, AgentRunOwnership)] = []
                var createdWorkspace = false
                var events: [AgentSessionLifecycleAuthority.Event] = []
                AgentSessionLifecycleAuthority.setEventObserverForTesting { events.append($0) }

                @MainActor
                func cleanup() async {
                    AgentSessionLifecycleAuthority.setEventObserverForTesting(nil)
                    for (session, attempt) in attempts {
                        _ = session.endRunAttempt(ifCurrent: attempt, source: "host context commit projection cleanup")
                    }
                    await window.agentModeViewModel.test_retireAndCancelFixture()
                    await window.tearDown()
                    WindowStatesManager.shared.unregisterWindowState(window)
                    if createdWorkspace {
                        _ = await authority.delete(workspaceID: workspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                        let dir = fileURL.deletingLastPathComponent()
                        if FileManager.default.fileExists(atPath: dir.path) {
                            try? FileManager.default.removeItem(at: dir)
                        }
                    }
                    await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                }

                @MainActor
                func canonicalTab() async throws -> (tab: ComposeTabState, contextRevision: UInt64?) {
                    let rawSnapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                    let snapshot = try XCTUnwrap(rawSnapshot)
                    let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                    let found = try XCTUnwrap(decoded.composeTabs.first { $0.id == tab.id })
                    let revision = snapshot.contexts.first { $0.metadata.identity.contextID == tab.id }?.revisions.workingRevision
                    return (found, revision)
                }

                @MainActor
                func windowTab() -> ComposeTabState? {
                    window.workspaceManager.workspace(withID: workspace.id)?.composeTabs.first { $0.id == tab.id }
                }

                do {
                    let created = try await authority.create(workspace, fileURL: fileURL)
                    XCTAssertEqual(created.disposition, .applied)
                    createdWorkspace = true
                    let persisted = AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: tab.id,
                        name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue
                    )
                    _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)

                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                    let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                    XCTAssertTrue(switched.didSwitch)

                    let vm = window.agentModeViewModel
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                    let session = await vm.ensureSessionReady(tabID: tab.id, reconnectActiveProviders: false)
                    XCTAssertTrue(session.permitsBoundOperationAndSave)
                    let activation = try XCTUnwrap(vm.runtimeHost.workspaceActivation, "session must run on the independent host")
                    session.installRunID(UUID())
                    attempts.append((session, session.beginRunAttempt(source: "host context commit projection")))

                    let newPrompt = "Prompt written by context_builder discovery"
                    let newSelection = StoredSelection(selectedPaths: ["/fixture/Sources/Discovered.swift"])
                    let editing = update == .selectionWhileEditing || update == .discoveryWhileEditing
                    let typedText = "Still typing this prompt"
                    let typedName = "Custom window name"
                    let coordinator = try XCTUnwrap(window.workspaceManager.selectionCoordinator)
                    window.workspaceManager.markWorkspaceDirty(workspaceID: workspace.id)
                    let initialSave = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspace.id)
                    XCTAssertEqual(initialSave.workspaceID, workspace.id, initialSave.diagnosticCategory)
                    await window.workspaceManager.debugDrainScheduledSaves()
                    events.removeAll()
                    let rawSnapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                    let snapshot = try XCTUnwrap(rawSnapshot)
                    let command = try XCTUnwrap(SessionAdminWindows.command(for: sessionID))
                    let before = try await canonicalTab().tab
                    let mirrorsBefore = coordinator.selectionMirrorDebugSnapshot().workersCreated
                    var validations = 0
                    var competingWrite: Task<Void, Never>?
                    let validate: @MainActor @Sendable () async -> Bool = {
                        validations += 1
                        // The second check is inside the mutation gate, before durable IO.
                        // The editor has advanced beyond the tab's last captured text.
                        if update == .overlap, validations == 2 {
                            // Hold the first write inside the authority gate until a second
                            // writer has read exactly the same canonical snapshot.
                            let admitted = XCTestExpectation(description: "second writer saw the original snapshot")
                            competingWrite = Task { @MainActor in
                                do {
                                    _ = try await activation.commitHostSelection(
                                        StoredSelection(selectedPaths: ["/fixture/Later.swift"]),
                                        replacing: before.selection, in: snapshot, command: command, connectionID: UUID(),
                                        validatesOrigin: {
                                            admitted.fulfill()
                                            return true
                                        }
                                    )
                                    XCTFail("Both writes used the same revision")
                                } catch AgentHostWorkspaceResources.Failure.contextChanged {
                                    // The first write owns this revision.
                                } catch {
                                    XCTFail("Unexpected overlapping write error: \(error)")
                                }
                            }
                            let status = await XCTWaiter.fulfillment(of: [admitted], timeout: 3)
                            XCTAssertEqual(status, .completed)
                        }
                        if editing, validations == 2, var current = windowTab() {
                            current.name = typedName
                            current.contextOverrides.useOverridePrompt = true
                            current.contextOverrides.overridePromptText = "Window override"
                            window.workspaceManager.updateComposeTabStoredOnly(current, inWorkspaceID: workspace.id)
                            window.promptManager.promptText = typedText
                        }
                        return true
                    }

                    let receipt: DomainWorkspaceSnapshot? = if update == .selectionWhileEditing {
                        try await activation.commitHostSelection(
                            newSelection, replacing: before.selection, in: snapshot, command: command,
                            connectionID: UUID(), validatesOrigin: validate
                        )
                    } else {
                        try await activation.commitHostContext(
                            selection: newSelection, previous: before.selection, prompt: newPrompt, clearsPromptOverride: true,
                            in: snapshot, command: command, connectionID: UUID(), validatesOrigin: validate
                        )
                    }
                    XCTAssertNotNil(receipt)
                    if update == .overlap {
                        let attempted = try XCTUnwrap(competingWrite)
                        await attempted.value
                    }
                    XCTAssertGreaterThanOrEqual(validations, 2)
                    let committed = try await canonicalTab()
                    XCTAssertEqual(committed.tab.promptText, update == .selectionWhileEditing ? before.promptText : newPrompt)

                    try await AsyncTestWait.waitUntil("presenting window mirrors the host selection") {
                        let mirror = coordinator.selectionMirrorDebugSnapshot()
                        return windowTab()?.selection == newSelection && mirror.workersCreated > mirrorsBefore
                            && mirror.workersExited == mirror.workersCreated
                            && !window.workspaceManager.isSnapshotCommitSuspended(forTabID: tab.id)
                    }
                    XCTAssertEqual(window.promptManager.promptText, editing ? typedText : newPrompt)
                    XCTAssertEqual(windowTab()?.promptText, editing ? typedText : newPrompt, "A capture suspended by the file mirror must still preserve the editor")
                    if editing {
                        XCTAssertEqual(windowTab()?.name, typedName)
                        XCTAssertEqual(windowTab()?.contextOverrides.overridePromptText, "Window override")
                    } else {
                        XCTAssertEqual(windowTab()?.promptText, newPrompt)
                        XCTAssertFalse(events.contains { $0.reason == "stale_projection_reconciled" })
                    }

                    // Require a real autosave. A skipped or rejected capture would leave the
                    // host's canonical bytes untouched even if the editor were still stale.
                    window.workspaceManager.markWorkspaceDirty(workspaceID: workspace.id)
                    let nextSave = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspace.id)
                    XCTAssertEqual(nextSave.workspaceID, workspace.id, String(describing: nextSave))
                    if case .persisted = nextSave {} else { XCTFail("Expected a durable save, got \(nextSave)") }
                    await window.workspaceManager.debugDrainScheduledSaves()
                    let afterSave = try await canonicalTab()
                    let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: fileURL))
                    let savedTab = try XCTUnwrap(disk.composeTabs.first { $0.id == tab.id })
                    XCTAssertEqual(savedTab.promptText, afterSave.tab.promptText)
                    XCTAssertEqual(savedTab.name, afterSave.tab.name)
                    XCTAssertEqual(savedTab.selection, afterSave.tab.selection)
                    XCTAssertEqual(savedTab.contextOverrides, afterSave.tab.contextOverrides)
                    XCTAssertEqual(afterSave.tab.promptText, editing ? typedText : newPrompt)
                    XCTAssertEqual(afterSave.tab.selection, newSelection)
                    if editing {
                        XCTAssertEqual(afterSave.tab.name, typedName)
                        XCTAssertTrue(afterSave.tab.contextOverrides.useOverridePrompt)
                        XCTAssertEqual(afterSave.tab.contextOverrides.overridePromptText, "Window override")
                    } else {
                        XCTAssertEqual(afterSave.contextRevision, committed.contextRevision, "Review mode requires an unchanged context revision")
                    }

                    // Adoption is one-shot: a later unsaved window edit still wins over the same canonical bytes.
                    var edited = try XCTUnwrap(windowTab())
                    edited.promptText = "Unsaved window edit"
                    window.workspaceManager.updateComposeTabStoredOnly(edited)
                    XCTAssertNil(activation.hostContextWrites(for: edited.id), "An adopted commit must not be offered again")
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    }
#endif
