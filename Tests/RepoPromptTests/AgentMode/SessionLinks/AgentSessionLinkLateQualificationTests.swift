import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class AgentSessionLinkLateQualificationTests: XCTestCase {
        func testClaudeRunnerUsesOnlyCatalogReturnedBeforePhysicalInput() async throws {
            try await exerciseRunner(.claudeCode)
        }

        func testCodexReconnectUsesOnlyCatalogReturnedBeforePhysicalInput() async throws {
            try await exerciseRunner(.codexExec)
        }

        func testClaudeRunnerRetainsActualOfferAcrossBenignPolicyRenewalAndUnrelatedRevisionChurn() async throws {
            try await exerciseRetainedOffer(.benign)
        }

        func testAbsentOfferCannotResurrectUntilFreshPositiveList() async throws {
            try await exerciseRetainedOffer(.absentThenFresh)
        }

        func testRegistrationReplacementCannotInheritPredecessorOffer() async throws {
            try await exerciseRetainedOffer(.registrationReplacement)
        }

        func testReconnectionCannotInheritPredecessorOffer() async throws {
            try await exerciseRetainedOffer(.reconnect)
        }

        func testAmbiguousReturnedDefinitionCannotRetainOffer() async throws {
            try await exerciseRetainedOffer(.ambiguous)
        }

        func testCatalogCaptureCannotBorrowAnotherBindingIncarnation() async throws {
            try await exerciseRetainedOffer(.mismatchedIngress)
        }

        func testAvailabilityProducerABAVetoesRetainedOffer() async throws {
            try await exerciseRetainedOffer(.availabilityABA)
        }

        func testActualOfferCapturesConsentExpiryWithoutTimer() async throws {
            try await exerciseRetainedOffer(.expiry)
        }

        func testCommittedDeletionInvalidatesActualOfferBeforeCleanup() async throws {
            try await exerciseRetainedOffer(.committedDeletion)
        }

        func testReversibleDeletionInvalidatesActualOffersOnBeginAndFailure() async throws {
            try await exerciseRetainedOffer(.failedDeletion)
        }

        private enum RetainedOfferCase {
            case benign, absentThenFresh, reconnect, ambiguous, mismatchedIngress, availabilityABA, expiry, committedDeletion, failedDeletion, registrationReplacement

            var qualifies: Bool {
                self == .benign || self == .absentThenFresh || self == .expiry
            }
        }

        private func exerciseRetainedOffer(_ scenario: RetainedOfferCase) async throws {
            try await MCPSharedServerTestLease.shared.withIsolatedBootstrapSocket { _ in
                try await self.exerciseRunner(.claudeCode, catalogBeforeSend: scenario.qualifies, retainedOffer: scenario)
            }
        }

        private func exerciseRunner(_ kind: AgentProviderKind) async throws {
            // These are the two sides of the physical-input boundary, not provider permutations.
            for beforeSend in [true, false] {
                try await MCPSharedServerTestLease.shared.withIsolatedBootstrapSocket { _ in
                    try await self.exerciseRunner(kind, catalogBeforeSend: beforeSend)
                }
            }
        }

        private func exerciseRunner(_ kind: AgentProviderKind, catalogBeforeSend: Bool, retainedOffer: RetainedOfferCase? = nil) async throws {
            let reusesConnection = retainedOffer != nil
            let manager = ServerNetworkManager.shared
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
            let windowID = window.windowID
            WindowStatesManager.shared.registerWindowState(window)
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let registration = try await AppDomainRuntimeComposition.shared.register(window.mcpServer.windowMCPToolCatalogService)
            let vm = window.agentModeViewModel
            let wasClaudeConnected = window.apiSettingsViewModel.isClaudeCodeConnected
            let wasCodexConnected = window.apiSettingsViewModel.isCodexConnected
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let wasDecisionSuppressed = bridge.delegationScopes.test_suppressDecisionDelivery
            let provider = HeldDiscoveryProvider()
            let clientName = kind == .codexExec ? AgentProviderKind.codexMCPClientID : AgentProviderKind.claudeMCPClientID
            let runID = UUID()
            var runRouteID = windowID
            var fixtureWorkspace: WorkspaceModel?
            let authority = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: windowID)
            let observerTab = UUID()
            let targetTab = UUID()
            var transports: [PersistentMCPTestEndpoint] = []
            var initialPolicy: MCPRunRoutingCleanupReceipt?
            var grant: DomainAgentSessionLinkReference?
            var session: AgentTabSession?
            var native: ClaudeNativeProcessSessionController?
            var expiringScope: DomainDelegationScopeRecord?
            let codex = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder(), processID: getpid())
            let frames = WrittenFrames()
            let cleanup: @MainActor () async -> Void = {
                session?.oversight.autoWakeOnUpdates = false
                session?.agentTask?.cancel()
                session?.codexEventTask?.cancel()
                if let native { await native.shutdown() }
                await codex.shutdown()
                await session?.agentTask?.value
                await provider.shutdown()
                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                await manager.debugSetCatalogOfferRouteForTesting(nil)
                if let expiringScope {
                    bridge.delegationScopes.revoke(scopeID: expiringScope.id)
                }
                bridge.delegationScopes.test_suppressDecisionDelivery = wasDecisionSuppressed
                if let grant {
                    await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation)
                }
                for transport in transports {
                    transport.client.close()
                    await transport.connectionManager.stop()
                    await manager.debugRemoveConnection(transport.connectionID)
                }
                if let initialPolicy { await manager.cleanupRunRoutingState(ownedBy: initialPolicy) }
                await manager.clearClientConnectionPolicy(for: clientName, windowID: runRouteID, runID: runID)
                await manager.cleanupRunRoutingState(for: runID, windowID: runRouteID)
                window.apiSettingsViewModel.isClaudeCodeConnected = wasClaudeConnected
                window.apiSettingsViewModel.isCodexConnected = wasCodexConnected
                await vm.test_retireAndCancelFixture()
                await window.tearDown()
                if let fixtureWorkspace {
                    let deleted = await authority.delete(workspaceID: fixtureWorkspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied)
                    let directory = window.workspaceManager.workspaceFileURL(for: fixtureWorkspace).deletingLastPathComponent()
                    if FileManager.default.fileExists(atPath: directory.path) {
                        do { try FileManager.default.removeItem(at: directory) }
                        catch { XCTFail("Remove late-qualification fixture storage: \(error)") }
                    }
                }
                await AppDomainRuntimeComposition.shared.unregister(registration.handle)
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            do {
                await window.workspaceManager.awaitInitialized()
                var workspace = WorkspaceModel(name: "Late catalog qualification", repoPaths: [])
                workspace.composeTabs = [
                    ComposeTabState(id: observerTab, name: "Observer", activeAgentSessionID: UUID()),
                    ComposeTabState(id: targetTab, name: "Target", activeAgentSessionID: UUID())
                ]
                workspace.activeComposeTabID = observerTab
                let created = try await authority.create(workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace))
                guard created.disposition == .applied else { throw MCPError.internalError("Late-qualification fixture workspace was not committed") }
                fixtureWorkspace = workspace
                for tab in workspace.composeTabs {
                    let payload = try AgentSession(id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: workspace.id, composeTabID: tab.id, name: tab.name, agentKind: kind.rawValue, autoWakeOnOversightUpdates: false)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                }
                let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await projection.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                XCTAssertTrue(switched.didSwitch)
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adopted)
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                let observer = await vm.ensureSessionReady(tabID: observerTab, reconnectActiveProviders: false)
                session = observer
                let target = await vm.ensureSessionReady(tabID: targetTab, reconnectActiveProviders: false)
                observer.installRunID(runID)
                observer.appendItem(.user("ordinary baseline", sequenceIndex: observer.nextSequenceIndex))
                observer.appendItem(.assistant("ordinary conclusion", sequenceIndex: observer.nextSequenceIndex))
                observer.runState = .completed
                vm.refreshDerivedTranscriptState(for: observer, publishActivePresentation: false)
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: observerTab)
                let exactRouteID = endpoint.windowID
                runRouteID = exactRouteID
                XCTAssertNotEqual(exactRouteID, windowID, "Provider policy belongs to the admitted writer's route")
                let targetID = try XCTUnwrap(target.activeAgentSessionID)
                if retainedOffer == .expiry {
                    let grantee = endpoint.sessionID
                    bridge.delegationScopes.test_suppressDecisionDelivery = true
                    let request = try bridge.delegationScopes.requestScope(
                        requesterSessionID: grantee, requesterTabID: nil, kind: .session(targetSessionID: targetID),
                        capabilities: [.observe, .control, .restructure], guardrails: .init(), expiresInSeconds: 60,
                        reason: nil, idempotencyKey: nil
                    ).get()
                    expiringScope = try bridge.delegationScopes.approve(requestID: request.id).get()
                }
                let added = await bridge.addMonitorLink(pair: .init(observerSessionID: endpoint.sessionID, targetSessionID: targetID, sourceScopeID: expiringScope?.id))
                guard case .added = added else {
                    XCTFail("Fixture link admission: \(added)")
                    throw CancellationError()
                }
                let links = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: endpoint.sessionID)
                let link = try XCTUnwrap(links.items.first)
                grant = .init(linkID: link.linkID, generation: link.generation)
                // Only the retention cases begin with a positive actual list. No fixture installs
                // a positive projection, expected definition, or route token.
                if !reusesConnection {
                    await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in tools.filter { $0.name != MCPWindowToolName.selfNoop } }
                }
                let catalogAttempt = observer.beginRunAttempt(source: "late-catalog initial provider route")
                defer { _ = observer.endRunAttempt(ifCurrent: catalogAttempt, source: "late-catalog fixture cleanup") }
                let origin = vm.runtimeHost
                let policyReceipt = await manager.installClientConnectionPolicy(
                    for: clientName, windowID: runRouteID, restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                    oneShot: true, reason: "late-catalog fixture", ttl: 60, tabID: observerTab, runID: runID,
                    additionalTools: reusesConnection ? AgentModeMCPPolicyInstaller.additionalTools(for: kind) : nil,
                    purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: false,
                    requiresExpectedAgentPID: true,
                    routingOwner: origin.route, originatingContextSource: origin.originatingContextSource
                )
                let registration = try XCTUnwrap(policyReceipt, "The initial catalog must belong to the exact host run")
                initialPolicy = registration
                await manager.setEnabled(true)
                let peerPID = getpid()
                await manager.registerExpectedAgentPID(peerPID, for: clientName, runID: runID, registration: registration)
                let initial = try await PersistentMCPTestEndpoint.make(label: "late-catalog-initial", networkManager: manager, clientName: clientName, useProductionAgentAdmission: true, requiredToolNames: [MCPWindowToolName.agentSessionLink])
                transports.append(initial)
                await provider.attach(initial)
                let committed = await manager.isRunRouteAuthoritativelyCommitted(runID: runID, windowID: exactRouteID, tabID: observerTab, expectedAgentPID: peerPID, registration: registration)
                XCTAssertTrue(committed, "A retained offer starts on a PID-verified provider route, not debug admission")
                _ = try await provider.listTools()
                XCTAssertEqual(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer), reusesConnection)
                let initialOffer = await manager.debugRunCatalogProjection(for: runID)
                if retainedOffer == .registrationReplacement {
                    let prior = try XCTUnwrap(initialOffer)
                    let token = try XCTUnwrap(prior.routeToken)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                    let before = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: prior.projectionRevision)
                    XCTAssertTrue(before)
                    let registry = AppDomainRuntimeComposition.shared.runtime.toolRegistry
                    let scope = MCPDomainToolRegistrationScope.window(id: token.observerEndpoint.windowID)
                    let existing = await registry.resolve(toolName: MCPWindowToolName.selfNoop, scope: scope)
                    let resolved = try XCTUnwrap(existing)
                    let removed = await registry.unregister(resolved.handle)
                    XCTAssertEqual(removed, .removed)
                    let replacement = try await registry.register(
                        registrationID: MCPDomainToolRegistrationID(), scope: scope, bindings: [resolved.binding]
                    )
                    XCTAssertNotEqual(replacement, resolved.handle)
                    let after = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(after, "Identical tool bytes at a replacement registration are not the original offer")
                    _ = await registry.unregister(replacement)
                    await cleanup()
                    return
                }
                XCTAssertTrue(observer.endRunAttempt(ifCurrent: catalogAttempt, source: "late-catalog begin idle qualification"))
                observer.isPreparingInitialWorktree = true
                observer.oversight.autoWakeOnUpdates = true
                target.installRunID(UUID())
                _ = target.beginRunAttempt(source: "late-catalog ordinary cause")
                target.runState = .running
                target.appendItem(.assistant("ordinary cause", sequenceIndex: target.nextSequenceIndex))
                await vm.runService.test_publishNaturalCompletion(target)
                await bridge.test_settleTargetPublications()
                await bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
                let attempt = try XCTUnwrap(observer.oversight.pendingAutoWake)
                attempt.task?.cancel()
                await attempt.task?.value
                let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: attempt.wakeID)
                let early = try XCTUnwrap(vm.linkExecutionRuntime.agentSessionLinkPromptClaim(for: observer, dispatchID: dispatchID))
                XCTAssertFalse(early.routineQuietCheckIn)
                observer.isPreparingInitialWorktree = false
                XCTAssertNotNil(vm.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: attempt.wakeID, endpoint: endpoint))
                if retainedOffer == .committedDeletion {
                    let prior = try XCTUnwrap(initialOffer)
                    let route = try XCTUnwrap(prior.routeToken)
                    XCTAssertNotNil(prior.returnedCatalog?[MCPWindowToolName.becomeOverseer])
                    let before = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertTrue(before)
                    XCTAssertNotNil(vm.linkExecutionRuntime.agentSessionLinkBootstrapState(for: endpoint))
                    let registry = AgentSessionDeletionRegistry.shared
                    let oldCommit = registry.commitObserver
                    let oldChange = registry.changeObserver
                    let gate = TestReleaseFence(name: "committed deletion before authority cleanup")
                    defer {
                        gate.release()
                        registry.commitObserver = oldCommit
                        registry.changeObserver = oldChange
                    }
                    registry.commitObserver = { sessionID, origin, fileRemoved in
                        if sessionID == endpoint.sessionID { await gate.enterAndWait() }
                        await oldCommit?(sessionID, origin, fileRemoved)
                    }
                    // Begin notifies the existing eligibility audit normally; only commit cleanup
                    // waits at the gate. No file deletion is invoked.
                    let token = try registry.beginDurableDeletion(sessionID: endpoint.sessionID)
                    defer { registry.didFailDurableDeletion(token) }
                    let during = try await provider.listTools()
                    XCTAssertFalse(during.contains(MCPWindowToolName.selfNoop), "The canonical writer is already suspended during deletion")
                    let supportBeforeCommit = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(supportBeforeCommit)
                    XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    let deletionInProgressRevision = ServerNetworkManager.catalogAdvertisementRevision
                    let deletion = Task { @MainActor in await registry.didCommitDurableDeletion(token) }
                    guard await gate.waitUntilEntered() else {
                        gate.release()
                        await deletion.value
                        throw CancellationError()
                    }
                    do {
                        XCTAssertTrue(registry.isPermanentlyDeleted(sessionID: endpoint.sessionID))
                        XCTAssertNil(vm.linkExecutionRuntime.agentSessionLinkBootstrapState(for: endpoint))
                        let currentInputs = await manager.debugCurrentRunCatalogOfferInputs(for: runID)
                        let retained = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                        // Sample the independent physical fence before a fresh list can replace
                        // the observation. Acquisition admits ordinary owed work, not quiet permission.
                        let reserved = try XCTUnwrap(vm.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: dispatchID, observerSessionID: endpoint.sessionID))
                        XCTAssertFalse(reserved.routineQuietCheckIn)
                        let hintCurrent = vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer)
                        let acquired = vm.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: observer, dispatchID: dispatchID)
                        vm.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: observer, dispatchID: dispatchID)
                        XCTAssertNotEqual(ServerNetworkManager.catalogAdvertisementRevision, deletionInProgressRevision, "Commit must publish its own eligibility change before asynchronous cleanup")
                        XCTAssertFalse(retained, "A committed deletion cannot resurrect the earlier offer")
                        XCTAssertNotEqual(currentInputs, prior.offerInputs)
                        XCTAssertFalse(hintCurrent)
                        XCTAssertTrue(acquired, "Ordinary acquisition remains independent of quiet eligibility")
                        XCTAssertTrue(frames.userMessages.isEmpty)
                        XCTAssertTrue(codex.startedTurns.isEmpty)
                        let names = try await provider.listTools()
                        XCTAssertFalse(names.contains(MCPWindowToolName.becomeOverseer), "A fresh actual list must reflect the committed tombstone")
                        XCTAssertFalse(names.contains(MCPWindowToolName.selfNoop), "An existing outbound link does not bypass the suspended writer")
                        let linksAwaitingCleanup = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: endpoint.sessionID)
                        XCTAssertTrue(
                            linksAwaitingCleanup.items.contains { $0.linkID == link.linkID && $0.generation == link.generation },
                            "Absence from the catalog must precede cleanup of the original outbound link"
                        )
                        XCTAssertNotEqual(Set(names), try Set(XCTUnwrap(prior.returnedCatalog).keys))
                    } catch {
                        gate.release()
                        await deletion.value
                        throw error
                    }
                    gate.release()
                    await deletion.value
                    registry.commitObserver = oldCommit
                    registry.changeObserver = oldChange
                    await cleanup()
                    return
                }
                if retainedOffer == .failedDeletion {
                    let registry = AgentSessionDeletionRegistry.shared
                    let prior = try XCTUnwrap(initialOffer)
                    let route = try XCTUnwrap(prior.routeToken)
                    let supportBeforeBegin = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertTrue(supportBeforeBegin)
                    let before = ServerNetworkManager.catalogAdvertisementRevision
                    let token = try registry.beginDurableDeletion(sessionID: endpoint.sessionID)
                    defer { registry.didFailDurableDeletion(token) }
                    XCTAssertNotEqual(ServerNetworkManager.catalogAdvertisementRevision, before)
                    let oldSupport = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(oldSupport, "Beginning deletion changes bootstrap eligibility before cleanup")
                    XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    let suspended = try await provider.listTools()
                    XCTAssertFalse(suspended.contains(MCPWindowToolName.selfNoop), "An actual list cannot renew an offer while the exact writer is suspended")
                    let inProgress = ServerNetworkManager.catalogAdvertisementRevision
                    registry.didFailDurableDeletion(token)
                    XCTAssertNil(registry.state(forSessionID: endpoint.sessionID))
                    XCTAssertNotEqual(ServerNetworkManager.catalogAdvertisementRevision, inProgress)
                    let afterFailure = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: prior.projectionRevision)
                    XCTAssertFalse(afterFailure, "Failure restores eligibility but cannot resurrect the pre-deletion offer")
                    XCTAssertFalse(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    _ = try await provider.listTools()
                    XCTAssertTrue(vm.linkExecutionRuntime.selfNoopHintIsCurrent(for: observer))
                    XCTAssertTrue(frames.userMessages.isEmpty)
                    XCTAssertTrue(codex.startedTurns.isEmpty)
                    await cleanup()
                    return
                }
                // The real socket peer is XCTest, while the controlled Claude transport writes
                // to a frame recorder. Supply the already committed process proof to the lease;
                // ordinary transfer still validates PID, policy, connection and new attempt.
                if reusesConnection, retainedOffer != .reconnect {
                    origin.route.test_existingProcessForBootstrap = { spec in
                        guard spec.runID == runID, spec.windowID == exactRouteID, spec.tabID == observerTab,
                              await manager.isRunRouteAuthoritativelyCommitted(runID: runID, windowID: exactRouteID, tabID: observerTab, expectedAgentPID: peerPID, registration: registration)
                        else { return nil }
                        return .init(receipt: registration, pid: peerPID)
                    }
                }
                origin.route.test_afterExpectedPIDPolicyArmed = { spec, registration in
                    guard let name = spec.clientName else { return false }
                    await manager.registerExpectedAgentPID(getpid(), for: name, runID: spec.runID, registration: registration)
                    if let retainedOffer {
                        if retainedOffer == .benign || retainedOffer == .expiry {
                            let currentInputs = await manager.debugCurrentRunCatalogOfferInputs(for: runID)
                            XCTAssertEqual(initialOffer?.offerInputs, currentInputs, "Only a semantically benign renewal may retain an offer")
                        }
                        let prior = try? XCTUnwrap(initialOffer)
                        if retainedOffer == .mismatchedIngress {
                            // Model a captured token just before rebinding, with colliding per-session
                            // revision values. Actual definitions still come from the real socket list.
                            await manager.debugSetCatalogOfferRouteForTesting { route in
                                guard let route else { return nil }
                                let endpoint = route.observerEndpoint
                                return .init(
                                    runID: route.runID,
                                    observerEndpoint: .init(
                                        windowID: endpoint.windowID, workspaceID: endpoint.workspaceID,
                                        tabID: endpoint.tabID, sessionID: endpoint.sessionID,
                                        persistentBindingGeneration: UUID(),
                                        bindingTransitionGeneration: endpoint.bindingTransitionGeneration
                                    ),
                                    connectionID: route.connectionID,
                                    routingAuthorityGeneration: route.routingAuthorityGeneration,
                                    connectionLifecycleGeneration: route.connectionLifecycleGeneration
                                )
                            }
                        }
                        if retainedOffer == .availabilityABA {
                            ToolAvailabilityStore.shared.debugDisableAndReenableWithoutPersistenceForTesting(MCPWindowToolName.selfNoop)
                        }
                        if retainedOffer == .absentThenFresh || retainedOffer == .reconnect {
                            await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in tools.filter { $0.name != MCPWindowToolName.selfNoop } }
                        } else if retainedOffer == .ambiguous {
                            await manager.debugSetReturnedCatalogToolsForTesting { tools, _ in
                                tools + tools.filter { $0.name == MCPWindowToolName.selfNoop }
                            }
                        }
                        do {
                            if retainedOffer == .benign, let prior, let token = prior.routeToken {
                                let registry = AppDomainRuntimeComposition.shared.runtime.toolRegistry
                                let existing = await registry.resolve(toolName: MCPWindowToolName.agentSessionLink, scope: .window(id: token.observerEndpoint.windowID))
                                let binding = try XCTUnwrap(existing?.binding)
                                let unrelated = try await registry.registerWithResult(
                                    registrationID: MCPDomainToolRegistrationID(), scope: .window(id: Int.max), bindings: [binding]
                                )
                                _ = await registry.unregister(unrelated.handle)
                                try await Self.churnUnrelatedLinks(around: token.observerEndpoint)
                                let inputs = await manager.debugCurrentRunCatalogOfferInputs(for: runID)
                                XCTAssertNotEqual(inputs?.registryRevision, prior.offerInputs?.registryRevision)
                                XCTAssertNotEqual(inputs?.outboundRevision, prior.offerInputs?.outboundRevision)
                                XCTAssertNotEqual(inputs?.inboundRevision, prior.offerInputs?.inboundRevision)
                                let retained = await manager.hasCurrentReturnedTool(
                                    AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: token, projectionRevision: prior.projectionRevision
                                )
                                XCTAssertTrue(retained, "Unrelated window and link churn must not invalidate a direct offer on this socket")
                            }
                            if retainedOffer == .reconnect {
                                let next = try await PersistentMCPTestEndpoint.make(label: "retained-offer-reconnect", networkManager: manager, clientName: name, useProductionAgentAdmission: true, requiredToolNames: [MCPWindowToolName.agentSessionLink])
                                transports.append(next)
                                await provider.attach(next)
                            }
                            if retainedOffer == .absentThenFresh || retainedOffer == .reconnect || retainedOffer == .ambiguous || retainedOffer == .mismatchedIngress {
                                _ = try await provider.listTools()
                            }
                            await manager.debugSetCatalogOfferRouteForTesting(nil)
                            if retainedOffer == .mismatchedIngress {
                                let captured = await manager.debugRunCatalogProjection(for: runID)
                                XCTAssertNil(captured?.returnedCatalog, "A list must not associate another binding's barriers or expiry with its shaped response")
                            }
                            if let prior, let token = prior.routeToken, retainedOffer != .benign, retainedOffer != .expiry {
                                let oldSupport = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: token, projectionRevision: prior.projectionRevision)
                                XCTAssertFalse(oldSupport, "A later absent/ambiguous list, reconnect or producer ABA cannot reuse a positive predecessor")
                            }
                            if retainedOffer == .absentThenFresh {
                                await manager.debugSetReturnedCatalogToolsForTesting(nil)
                                let absentProjection = await manager.debugRunCatalogProjection(for: runID)
                                let absent = try XCTUnwrap(absentProjection)
                                let token = try XCTUnwrap(absent.routeToken)
                                let restoredWithoutList = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: token, projectionRevision: absent.projectionRevision)
                                XCTAssertFalse(restoredWithoutList, "Restored expected presence is not a returned offer")
                                _ = try await provider.listTools()
                            }
                        } catch {
                            XCTFail("Retention edge fixture failed: \(error)")
                        }
                        return await manager.isRunRouteAuthoritativelyCommitted(runID: spec.runID, windowID: spec.windowID, tabID: spec.tabID, expectedAgentPID: peerPID, registration: registration)
                    }
                    if catalogBeforeSend {
                        await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    }
                    do {
                        let next = try await PersistentMCPTestEndpoint.make(label: "late-catalog-current-policy", networkManager: manager, clientName: name, useProductionAgentAdmission: true, requiredToolNames: [MCPWindowToolName.agentSessionLink])
                        transports.append(next)
                        await provider.attach(next)
                        _ = try await provider.listTools()
                        try await Self.assertReturnedDeclaration(runID: spec.runID, expected: catalogBeforeSend)
                        let committed = await manager.isRunRouteAuthoritativelyCommitted(runID: spec.runID, windowID: spec.windowID, tabID: spec.tabID, expectedAgentPID: getpid(), registration: registration)
                        await manager.clearExpectedAgentPID(getpid(), for: name, runID: spec.runID, registration: registration)
                        return committed
                    } catch {
                        XCTFail("Actual startup catalog failed: \(error)")
                        await manager.clearExpectedAgentPID(getpid(), for: name, runID: spec.runID, registration: registration)
                        return false
                    }
                }
                defer {
                    origin.route.test_existingProcessForBootstrap = nil
                    origin.route.test_afterExpectedPIDPolicyArmed = nil
                }
                if kind == .claudeCode {
                    window.apiSettingsViewModel.isClaudeCodeConnected = true
                    let config = ClaudeCodeAgentConfig.discovery(commandName: "/usr/bin/false", runtimeVariant: .standard)
                    let controller = ClaudeNativeProcessSessionController(host: ClaudeNativeSessionAppHost(), runID: runID, tabID: observerTab, windowID: exactRouteID, workspacePath: nil, config: config)
                    native = controller
                    await controller.test_installConfigurationTransport(initialized: reusesConnection, controlRequest: { _ in ["session_id": "late-catalog-claude"] }, write: { frames.append($0) })
                    let runtimeConfig = ClaudeCompatiblePluginBridge.runtimeConfig(from: config, mode: .agentMode)
                    observer.claudeController = ClaudeCompatibleNativeSessionAdapter(runtimeConfig: runtimeConfig, routingIdentity: (runID, exactRouteID)) { controller }
                    let binding = vm.providerBindingService
                    let runtime = ClaudeControllerLaunchPolicy.resolve(permissionMode: binding.runtimePermission(for: kind, profile: observer.permissionProfile).claudePermissionMode, profile: observer.permissionProfile, defaults: binding.preferences.defaults, securePermissions: binding.preferences.securePermissions)
                    let permission = ClaudeAgentToolPreferences.resolvePermissionMode(requestedMode: runtime.permissionMode ?? observer.permissionProfile.claudePermissionMode, agentKind: kind, selectedModelRaw: observer.selectedModelRaw, unsupportedAutoFallback: .autoApproveEdits)
                    try vm.test_claudeCoordinator.test_setControllerLaunchSettings(.init(runtimeVariant: .standard, workspacePath: vm.effectiveWorkspacePath(for: observer), permissionMode: permission.effectiveMode, allowNativeBashTool: runtime.allowNativeBashTool, mcpStrictMode: runtime.mcpStrictMode), for: observer)
                } else {
                    window.apiSettingsViewModel.isCodexConnected = true
                    codex.expectRouting(runID: runID, routeID: exactRouteID, owner: origin.route)
                    observer.codexController = codex
                    observer.codexNeedsReconnect = true
                    observer.codexControllerPermissionProfile = observer.permissionProfile
                    observer.codexControllerTaskLabelKind = observer.mcpControlContext?.taskLabelKind
                    observer.codexControllerWorkspacePaths = try vm.codexRuntimeWorkspacePaths(for: observer)
                    observer.codexControllerFeatureState = .init(computerUseEnabled: false, goalSupportEnabled: CodexGoalSupport.isEnabled, reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled, memoriesEnabled: CodexMemories.isEnabled, capabilities: vm.providerBindingService.codexCapabilitiesForLaunch(isMCPRelated: observer.isMCPRelated))
                }
                let outcome = AgentRunStartOutcomeRecorder()
                await vm.startAgentRun(tabID: observerTab, initialMessage: "", directStartOptions: .laneUpdate(wakeID: attempt.wakeID), startOutcome: outcome)
                XCTAssertEqual(outcome.outcome, .accepted)
                try await AsyncTestWait.waitUntil("one real runner physical input") { kind == .claudeCode ? !frames.userMessages.isEmpty : !codex.startedTurns.isEmpty }
                let sent = kind == .claudeCode ? frames.userMessages : codex.startedTurns
                if retainedOffer == .benign || retainedOffer == .expiry {
                    let retained = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(retained?.routeToken, initialOffer?.routeToken, "Renewal must not relabel the actual offer as a newer-generation list")
                    XCTAssertEqual(retained?.projectionRevision, initialOffer?.projectionRevision, "No re-list or replacement observation was manufactured")
                    XCTAssertEqual(transports.count, 1, "The initialized Claude process keeps its original socket")
                    if retainedOffer == .expiry {
                        let bound = try XCTUnwrap(expiringScope?.grant.guardrails.expiresAt)
                        XCTAssertEqual(retained?.offerExpiresAt, bound)
                        XCTAssertTrue(try XCTUnwrap(retained).hasUnchangedOffer(at: bound.addingTimeInterval(-0.001)))
                        XCTAssertFalse(try XCTUnwrap(retained).hasUnchangedOffer(at: bound), "The same offer becomes negative at the captured consent expiry, without any timer or mutation")
                    }
                }
                XCTAssertEqual(sent.count, 1)
                let sentText = try XCTUnwrap(sent.first)
                XCTAssertEqual(sentText.contains("Nothing needed? Call self_noop, then reply briefly."), catalogBeforeSend && kind == .claudeCode)
                XCTAssertEqual(sentText.contains("Nothing needed? Call self_noop."), catalogBeforeSend && kind == .codexExec)
                let owner = try XCTUnwrap(observer.activeRunOwnership)
                XCTAssertEqual(observer.quietLedger.routineWakeID(owner: owner) == attempt.wakeID, catalogBeforeSend)
                XCTAssertEqual(observer.quietLedger.hasOrdinaryOccurrence(owner: owner), !catalogBeforeSend)
                if !catalogBeforeSend {
                    await manager.debugSetReturnedCatalogToolsForTesting(nil)
                    let afterSendTools = try await provider.listTools()
                    XCTAssertTrue(afterSendTools.contains(MCPWindowToolName.selfNoop))
                    XCTAssertNil(observer.quietLedger.routineWakeID(owner: owner), "Post-send evidence never upgrades the attempt")
                    XCTAssertTrue(observer.quietLedger.hasOrdinaryOccurrence(owner: owner))
                }
                // Both providers acknowledge the owed batch; no routine debt remains.
                await bridge.test_settleTargetPublications()
                await bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
                let remaining = vm.agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID]
                XCTAssertFalse(remaining?.entries.contains { $0.isRoutineWakeEligible } ?? false)
                XCTAssertTrue(observer.liveItemIDs.contains(attempt.wakeID))
                XCTAssertEqual(kind == .claudeCode ? frames.userMessages.count : codex.startedTurns.count, 1)
                if let expiringScope {
                    let retainedSample = await manager.debugRunCatalogProjection(for: runID)
                    let retained = try XCTUnwrap(retainedSample)
                    let token = try XCTUnwrap(retained.routeToken)
                    let definition = AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition
                    let before = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: retained.projectionRevision)
                    XCTAssertTrue(before)
                    // Withdraw live consent before asynchronous link-row cleanup.
                    bridge.delegationScopes.linkConsent.replace([])
                    defer { bridge.delegationScopes.linkConsent.replace([expiringScope.grant]) }
                    let after = await manager.hasCurrentReturnedTool(definition, routeToken: token, projectionRevision: retained.projectionRevision)
                    XCTAssertFalse(after, "A matching offer cannot outlive its last outbound consent")
                    let unchanged = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(unchanged?.projectionRevision, retained.projectionRevision)
                }
                await cleanup()
            } catch {
                await cleanup()
                throw error
            }
        }

        private static func churnUnrelatedLinks(around endpoint: DomainAgentSessionLinkEndpointIdentity) async throws {
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            let unrelated = DomainAgentSessionLinkEndpointIdentity(
                windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: endpoint.bindingTransitionGeneration
            )
            for (observer, target) in [(endpoint, unrelated), (unrelated, endpoint)] {
                guard case let .reserved(reservation, _) = await authority.reserveLink(observer: observer, target: target) else {
                    XCTFail("Could not reserve unrelated link")
                    throw CancellationError()
                }
                let snapshot = DomainAgentSessionObservationSnapshot(
                    sessionID: target.sessionID, displayName: "Unrelated link fixture", providerDisplayName: nil,
                    status: .running, board: .empty, idleForSend: false, pendingInteractionKind: nil,
                    latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 1)
                )
                _ = await authority.activateLink(reservation: reservation, initialSnapshot: snapshot, sourcePublicationSequence: 0)
                guard case .revoked = await authority.revoke(linkID: reservation.linkID, generation: reservation.generation, reason: .userRequested) else {
                    XCTFail("Could not retire unrelated link")
                    throw CancellationError()
                }
            }
        }

        private static func assertReturnedDeclaration(runID: UUID, expected: Bool) async throws {
            let manager = ServerNetworkManager.shared
            let observed = await manager.debugRunCatalogProjection(for: runID)
            let projection = try XCTUnwrap(observed)
            let route = try XCTUnwrap(projection.routeToken)
            let returned = await manager.hasCurrentReturnedTool(AgentSessionLinkExecutionRuntime.selfNoopCatalogDefinition, routeToken: route, projectionRevision: projection.projectionRevision)
            XCTAssertEqual(returned, expected, "The real startup socket, not a supplied readiness result, establishes support")
        }

        private final class WrittenFrames: @unchecked Sendable {
            private let lock = NSLock()
            private var frames: [Data] = []
            func append(_ data: Data) {
                lock.withLock { frames.append(data) }
            }

            var userMessages: [String] {
                lock.withLock { frames }.compactMap { data in
                    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["type"] as? String == "user", let message = object["message"] as? [String: Any] else { return nil }
                    let content = message["content"] as? [[String: Any]]
                    return content?.compactMap { $0["text"] as? String }.joined()
                }
            }
        }
    }
#endif
