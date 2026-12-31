import Combine
import Foundation
import MCP
import Observation
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
@testable import RepoPromptDomainRuntime
import RepoPromptInstrumentation
@testable import RepoPromptMCPServer
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
extension AgentSessionLinkExecutionRuntimeTests {
    func testRemoteFollowUpReachesVisibleSessionOnIndependentHost() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .remoteFollowUp)
    }

    func testRemoteFollowUpPreservesOverseerBindingAndLink() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .remoteFollowUp, withOutboundLink: true)
    }

    func testVisibleWorkspaceRoundTripPreservesDispatchedAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true)
    }

    func testOrdinaryClosePreservesAttemptWhileAnotherWindowStaysOpen() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, leaveOtherWindowOpen: true)
    }

    func testFailedDetachedVisibleSaveWaitsForExplicitRecoveryAndLatestVisit() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, failFinalSave: true)
    }

    func testVisibleComposerFirstSendReachesTheNewSessionWriter() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.send))
    }

    func testNewChatKeepsSelectionThroughRepromptAndFirstSaveProjection() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.repromptRefresh))
    }

    func testInactiveNewChatKeepsItsFirstSendAndWriterWhenPresentationLeavesDuringSave() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.inactiveDraft))
    }

    func testPinningDuringFirstSaveKeepsTheFirstMessageAndWriter() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.pin))
    }

    func testSwitchingTabsDuringFirstSaveStillSendsTheFirstMessage() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.switchTabs))
    }

    func testExplicitStopDuringFirstSaveRestoresTheDraftWithoutProviderDispatch() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .firstMessage(.stop))
    }

    func testSwitchingTabsDuringVisibleStartupSendsAndFinishesInBackground() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .composerWhileSwitchingTabs)
    }

    func testCanonicalOversightPublishesRolesAndPolicyToTheAttachedWindow() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .oversightProjection)
    }

    func testCanonicalWorkspaceSwitchParksAndRestoresSavedOversight() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, submission: .oversightWorkspaceSwitch)
    }

    func testCanonicalDelegationDecisionResumesIdleSessionAcrossSeparatedHostRoute() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .delegationDecisionResume)
    }

    func testWakePolicyRequiresTheRestoredWriterAfterRebind() throws {
        let f = try fixture()
        let transition = f.session.beginPersistentBindingTransition()
        f.session.finishPersistentBindingTransition(generation: transition)
        let current = try XCTUnwrap(f.runtime.agentSessionLinkObserverEndpoint(tabID: f.session.tabID))
        XCTAssertNotEqual(f.endpoint, current)
        XCTAssertFalse(f.runtime.setWakePolicy(.automaticUpdates(true), for: f.endpoint))
        XCTAssertFalse(f.runtime.setWakePolicy(.automaticUpdates(true), for: current))
        XCTAssertFalse(f.session.oversight.autoWakeOnUpdates)

        f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        f.session.hasLoadedPersistedState = true
        XCTAssertFalse(f.runtime.setWakePolicy(.automaticUpdates(true), for: f.endpoint))
        XCTAssertTrue(f.runtime.setWakePolicy(.automaticUpdates(true), for: current))
        XCTAssertTrue(f.session.oversight.autoWakeOnUpdates)
    }

    func testCanonicalOversightSendSurvivesSwitchAndDeliversOnce() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, submission: .oversightWhileSwitchingTabs)
    }

    func testExplicitStopStillCancelsTheVisibleHostAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, explicitStop: true)
    }

    func testConfirmedWorkspaceDeletionDrainsDetachedVisibleAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, detachedShutdown: .workspaceDeletion)
    }

    func testWorkspaceSwitchCannotReclaimOutgoingHostClaimedByDeletionDuringAdoption() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, detachedShutdown: .workspaceDeletionDuringSwitch)
    }

    func testExplicitQuitBoundsDetachedVisibleDrainWithoutDroppingRequiredSave() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, detachedShutdown: .quit)
    }

    func testCommittedSessionDeletionDrainsOnlyTheDetachedWriter() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, detachedShutdown: .sessionDeletion)
    }

    func testExplicitRevocationCancelsTheLinkStartedVisibleAttempt() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, revokeLinkStartedRun: true)
    }

    func testRevocationDuringFirstSaveKeepsDeliveredRowWithoutStartingProvider() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, revokeLinkStartedRun: true, revokeDuringLinkSave: true)
    }

    func testLastWindowCloseKeepsOriginatingAskUserPendingAndAnswerable() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .question)
    }

    func testWorkspaceSwitchKeepsOriginatingAskUserPendingAndAnswerable() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .question)
    }

    func testLastWindowCloseKeepsOriginatingProtectedFileEditGitAndWorktrees() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .fileEdit)
    }

    func testWorkspaceSwitchKeepsOriginatingProtectedFileEditGitAndWorktrees() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .fileEdit)
    }

    func testLastWindowCloseDuringFileActionKeepsOriginatingRootAndSelection() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .fileAction)
    }

    func testWorkspaceSwitchDuringFileActionKeepsOriginatingRootAndSelection() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .fileAction)
    }

    func testLastWindowCloseKeepsOriginatingOracleAndHistory() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: false, heldTool: .oracle)
    }

    func testWorkspaceSwitchKeepsOriginatingOracleAndHistory() async throws {
        try await runVisibleLifetimeWitness(switchWorkspace: true, heldTool: .oracle)
    }

    func testCanonicalCodexComputerUseRecognizesPresentedTab() async throws {
        try await assertCanonicalCodexComputerUse(restored: false)
    }

    func testCanonicalCodexComputerUseRestoresAndRejectsSupersededArming() async throws {
        try await assertCanonicalCodexComputerUse(restored: true)
    }

    func testCanonicalCodexComputerUseBindsItsUnboundTab() async throws {
        try await assertCanonicalCodexComputerUse(restored: false, bindWhenArming: true)
    }

    func testCanonicalCodexComputerUseAttachesHostInstalledLaneOnlyOnLocalVisit() async throws {
        try await assertCanonicalCodexComputerUse(restored: true, hostInstalled: true)
    }

    func testDetachedRetainedHostSettlesHydrationOutOfPending() async throws {
        enum Outcome: CaseIterable {
            case missing, cancelled, cancelledBeforeRead, payload, sourceSuperseded
        }
        for outcome in Outcome.allCases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DetachedHydration-\(UUID())")
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "detached-hydration-\(UUID())", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
            let transport = MCPService(controller: ServerController(), hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {})
            addTeardownBlock { await transport.fullShutdown() }
            let providerResources = AgentRunProviderComposition(
                headless: { _, _ in preconditionFailure("Detached load settle must not start a provider") },
                acp: { _, _ in
                    XCTFail("Detached load settle must not start a provider")
                    return nil
                },
                controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
            )
            let sessionID = UUID()
            let tab = ComposeTabState(activeAgentSessionID: sessionID)
            var originWorkspace = WorkspaceModel(name: "Origin", repoPaths: [], customStoragePath: directory.appendingPathComponent("sessions-origin"))
            originWorkspace.composeTabs = [tab]
            originWorkspace.activeComposeTabID = tab.id

            let nextTab = ComposeTabState(activeAgentSessionID: nil)
            var nextWorkspace = WorkspaceModel(name: "Next", repoPaths: [], customStoragePath: directory.appendingPathComponent("sessions-next"))
            nextWorkspace.composeTabs = [nextTab]
            nextWorkspace.activeComposeTabID = nextTab.id

            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
            _ = try await authority.create(
                originWorkspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: originWorkspace)
            )
            _ = try await authority.create(
                nextWorkspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: nextWorkspace)
            )

            let hookEntered = AsyncStream<Void>.makeStream()
            let gate = AsyncStream<Void>.makeStream()
            let dataService = AgentSessionDataService.shared
            if outcome == .payload || outcome == .sourceSuperseded {
                let saved = AgentSession(
                    id: sessionID, name: "Saved", savedAt: Date(),
                    items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Saved transcript"))]
                )
                _ = try await dataService.saveAgentSession(saved, for: originWorkspace)
            }
            let holdHydration: @Sendable () async -> Void = {
                hookEntered.continuation.yield()
                for await _ in gate.stream {
                    break
                }
            }
            let window = makeVisibleLifetimeWindow(runtime: runtime, providerResources: providerResources, transport: transport)
            let agent = window.agentModeViewModel
            if outcome == .cancelledBeforeRead {
                agent.test_beforePersistedHydrationExecution = holdHydration
            } else {
                await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
                    guard preparedSessionID == sessionID else { return }
                    await holdHydration()
                }
            }
            addTeardownBlock {
                gate.continuation.finish()
                await dataService.test_setAfterHydrationPrepareHook(nil)
            }

            try await activateVisibleLifetimeWorkspace(originWorkspace, in: window)
            let outgoing = agent.runtimeHost
            addVisibleLifetimeHostCleanup(outgoing)

            agent.setAgentModeActive(true)
            for await _ in hookEntered.stream {
                break
            }

            let detachedSession = try XCTUnwrap(outgoing.scope.sessions[tab.id])
            let loadTask = try XCTUnwrap(detachedSession.persistedLoadTask)
            if case .pending = detachedSession.qualifiedRestorationReadiness {} else {
                return XCTFail("precondition: expected pending before workspace switch, got \(detachedSession.qualifiedRestorationReadiness)")
            }

            // Switch the presenter to another workspace while leaving the origin host retained and non-retiring.
            try await activateVisibleLifetimeWorkspace(nextWorkspace, in: window)
            XCTAssertTrue(agent.runtimeHost !== outgoing)
            XCTAssertFalse(outgoing.scope.isRetiring)
            XCTAssertTrue(outgoing.scope.sessions[tab.id] === detachedSession)

            if outcome == .cancelled || outcome == .cancelledBeforeRead {
                agent.cancelPersistedLoad(for: detachedSession)
            }
            if outcome == .sourceSuperseded {
                detachedSession.appendItem(.init(kind: .user, text: "Local transcript"))
            }
            gate.continuation.finish()
            await loadTask.value
            await dataService.test_setAfterHydrationPrepareHook(nil)

            switch outcome {
            case .missing:
                XCTAssertEqual(detachedSession.qualifiedRestorationReadiness.terminalFailure, .missingPayload)
            case .cancelled, .cancelledBeforeRead, .payload:
                XCTAssertTrue(detachedSession.qualifiedRestorationReadiness.isInterrupted, "Expected interrupted for \(outcome)")
                XCTAssertFalse(detachedSession.hasLoadedPersistedState)
                XCTAssertTrue(detachedSession.items.isEmpty)
            case .sourceSuperseded:
                XCTAssertEqual(detachedSession.qualifiedRestorationReadiness.terminalFailure, .sourceRevisionSuperseded)
                XCTAssertEqual(detachedSession.items.map(\.text), ["Local transcript"])
            }
            XCTAssertNotEqual(detachedSession.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)

            if outcome == .payload {
                addVisibleLifetimeHostCleanup(agent.runtimeHost)
                try await activateVisibleLifetimeWorkspace(originWorkspace, in: window)
                XCTAssertTrue(agent.runtimeHost === outgoing)
                XCTAssertTrue(agent.sessions[tab.id] === detachedSession)
                try await AsyncTestWait.waitUntil("present the interrupted exact origin") {
                    agent.ui.transcript.snapshot.panePresentation == .unavailable(.interrupted, retry: nil)
                }
                XCTAssertTrue(detachedSession.qualifiedRestorationReadiness.isInterrupted)
                XCTAssertFalse(detachedSession.permitsBoundOperationAndSave)

                let restored = await agent.retrySessionRestoration(tabID: tab.id, expectedSession: detachedSession)
                XCTAssertTrue(restored)
                XCTAssertTrue(detachedSession.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertTrue(detachedSession.permitsBoundOperationAndSave)
                XCTAssertEqual(detachedSession.items.map(\.text), ["Saved transcript"])
            }
        }
    }

    func testHostRetirementJoinsClosedControllerBeforeReleasingResources() async throws {
        let (host, f, resources, provider, _, _, _) = try await hostStartupFixture()
        let original = try host.scope.admit(session: f.session)
        host.scope.retainExecutableHost()
        XCTAssertTrue(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host })
        XCTAssertFalse(host.scope.isRetiring, "Presentation-independent retention does not retire the host")
        XCTAssertTrue(original.isCurrent, "Retention must preserve admitted writer currency")
        let outcome = AgentRunStartOutcomeRecorder()
        _ = try await host.scope.startup.start(
            session: f.session, initialMessage: "Run before retirement", startOutcome: outcome,
            claudeCoordinator: host.claudeCoordinator, links: f.runtime,
            environment: host.makeStartupEnvironment(resources: resources)
        )
        XCTAssertTrue(outcome.outcome.didStart)
        try await routeScriptedHostProvider(f.session)
        await f.session.agentTask?.value
        XCTAssertEqual(provider.promptedMessages.count, 1)
        let controller = try XCTUnwrap(f.session.acpController)
        // The installed controller is legitimately closed. A transport read is not an idle
        // witness; the host must join this exact controller's positive shutdown completion.
        await controller.shutdown()
        let drain = host.beginRetirement()
        XCTAssertFalse(host.route.isClosing, "Fencing admission does not acknowledge resource release")
        drain.attemptRecovery()
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertTrue(f.session.acpController === controller, "Drain must not erase controller identity to pass its fence")
        XCTAssertTrue(host.scope.hasReleasedWriterClaims)
        XCTAssertTrue(host.route.isClosing)
        XCTAssertFalse(f.session.isDirty, "Release requires the actual configured final save")
        XCTAssertFalse(AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === host }, "Only full drain/resource acknowledgement releases activation retention")
    }

    func testHostWorktreeContinuationCapturesCanonicalRequestWithoutJoiningItsProducer() async throws {
        for change in ["none", "stop", "carrier", "writer"] {
            let (host, f, _, provider, _, _, authority) = try await hostStartupFixture(
                canonicalWorkspace: true, boundCanonicalCarrier: true
            )
            let launcher = try XCTUnwrap(host.scope.worktrees.terminalContinuationLauncher)
            let command = try host.scope.admit(session: f.session)
            let stop = AgentRunStartStopFence(session: f.session)
            switch change {
            case "stop": f.session.stopState.invalidateScheduledStarts()
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
            case "carrier":
                let captured = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
                let snapshot = try XCTUnwrap(captured)
                var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == f.session.tabID }))
                workspace.composeTabs[index].activeAgentSessionID = UUID()
                let result = try await authority.replaceWorkingFailClosed(
                    workspace, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
                )
                XCTAssertEqual(result.disposition, .applied)
            default: break
            }
            host.scope.worktrees.beginPendingOperation()
            let returned = expectation(description: "launcher returns before its worktree producer exits: \(change)")
            let outcome = AgentRunStartOutcomeRecorder()
            let pending = Task {
                await launcher(command, "Canonical relocation continuation", .init(stopFence: stop), outcome)
                returned.fulfill()
            }
            await fulfillment(of: [returned], timeout: 3)
            host.scope.worktrees.endPendingOperation()
            await pending.value
            if change == "none" { try await routeScriptedHostProvider(f.session) }
            await f.session.agentTask?.value
            XCTAssertEqual(outcome.outcome.didStart, change == "none", change)
            XCTAssertEqual(provider.promptedMessages.count, change == "none" ? 1 : 0, change)
            if change == "none" {
                let first = try XCTUnwrap(provider.promptedMessages.first)
                XCTAssertTrue(first.userMessage.contains("Exact canonical prompt"))
                XCTAssertFalse(first.userMessage.contains("Unrelated tab prompt"))
            }
        }
    }

    func testProviderPolicyRoutesOnlyTheCanonicalHostCarrierWithoutPresentation() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, registersProviderRoute: true
        )
        let session = f.session
        let route = host.route
        let runID = try XCTUnwrap(session.runID)
        let network = ServerNetworkManager.shared
        let clientName = "canonical-provider-route-\(UUID())"
        route.installProviderContextSource { _, _ in
            XCTFail("The bootstrap receipt must never consult the physical route's default source")
            return nil
        }
        let originatingContextSource = host.originatingContextSource
        let initialSnapshot = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let initial = try XCTUnwrap(initialSnapshot)
        var initialWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: initial.document.documentBytes)
        let firstIndex = try XCTUnwrap(initialWorkspace.composeTabs.firstIndex { $0.id == session.tabID })
        let secondIndex = try XCTUnwrap(initialWorkspace.composeTabs.firstIndex { $0.id != session.tabID })
        let secondID = UUID()
        initialWorkspace.composeTabs[firstIndex].selection = .init(selectedPaths: ["First.swift"])
        initialWorkspace.composeTabs[secondIndex].selection = .init(selectedPaths: ["Second.swift"])
        initialWorkspace.composeTabs[secondIndex].activeAgentSessionID = secondID
        let prepared = try await authority.replaceWorkingFailClosed(
            initialWorkspace, fileURL: initial.document.fileURL, expectedWorkspaceRevision: initial.revisions.workingRevision
        )
        XCTAssertEqual(prepared.disposition, .applied)
        let secondTabID = initialWorkspace.composeTabs[secondIndex].id
        let second = host.scope.makeSession(tabID: secondTabID)
        second.installPersistentSessionBinding(.init(tabID: secondTabID, sessionID: secondID, workspaceID: f.endpoint.workspaceID))
        second.hasLoadedPersistedState = true
        second.recordRestorationAuthoritative(.persistedPayloadApplied)
        let secondRunID = UUID()
        second.installRunID(secondRunID)
        second.beginRunAttempt(source: "provider.route.other")
        func worktree(_ name: String) -> AgentSessionWorktreeBinding {
            .init(
                id: name,
                repositoryID: "route-fixture",
                repoKey: "root",
                logicalRootPath: "/workspace",
                worktreeID: name,
                worktreeRootPath: "/workspace-\(name)",
                source: "test"
            )
        }
        session.worktreeBindings = [worktree("first")]
        second.worktreeBindings = [worktree("second")]
        host.scope.replaceSessions([session.tabID: session, secondTabID: second])
        let secondPolicy = await network.installClientConnectionPolicy(
            for: clientName, windowID: host.routeID, restrictedTools: [], runID: secondRunID,
            purpose: .agentModeRun, routingOwner: route, originatingContextSource: originatingContextSource
        )
        let secondReceipt = try XCTUnwrap(secondPolicy)
        addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: secondReceipt) }
        let secondConnection = UUID()
        let secondInstallation = await route.installPendingPolicy(secondReceipt, connectionID: secondConnection, clientName: clientName, tabID: nil)
        let secondToken = try XCTUnwrap(secondInstallation?.token)
        let secondCommit = await route.canCommitPendingPolicy(secondReceipt, token: secondToken)
        XCTAssertTrue(secondCommit)
        let secondContext = try XCTUnwrap(route.runRouteBindings.tabContextByConnectionID[secondConnection])
        XCTAssertEqual(secondContext.tabID, secondTabID)
        XCTAssertEqual(secondContext.activeAgentSessionID, secondID)
        XCTAssertEqual(secondContext.selection.selectedPaths, ["Second.swift"])
        XCTAssertEqual(secondContext.worktreeBindings.map(\.worktreeID), ["second"])
        func installPolicy() async -> MCPRunRoutingCleanupReceipt? {
            await network.installClientConnectionPolicy(
                for: clientName, windowID: host.routeID, restrictedTools: [],
                runID: runID, purpose: .agentModeRun, routingOwner: route,
                originatingContextSource: originatingContextSource
            )
        }
        let withoutAttempt = await installPolicy()
        XCTAssertNil(withoutAttempt, "A run identifier alone confers no provider authority")
        session.beginRunAttempt(source: "provider.route.initial")
        let originalValue = await installPolicy()
        let original = try XCTUnwrap(originalValue)
        addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: original) }

        session.beginRunAttempt(source: "provider.route.successor")
        let stale = await route.installPendingPolicy(original, connectionID: UUID(), clientName: clientName, tabID: session.tabID)
        XCTAssertNil(stale, "An older policy cannot reacquire the successor attempt under the same run ID")
        let issued = await installPolicy()
        let receipt = try XCTUnwrap(issued)
        addTeardownBlock { await network.cleanupRunRoutingState(ownedBy: receipt) }
        let wrongConnection = UUID()
        let wrong = await route.installPendingPolicy(receipt, connectionID: wrongConnection, clientName: clientName, tabID: UUID())
        XCTAssertNil(wrong)
        XCTAssertNil(route.runRouteBindings.connectionID(forRunID: runID))

        let connection = UUID()
        let installation = await route.installPendingPolicy(receipt, connectionID: connection, clientName: clientName, tabID: nil)
        let installed = try XCTUnwrap(installation)
        XCTAssertEqual(installed.tabID, session.tabID)
        XCTAssertEqual(installed.workspaceID, f.endpoint.workspaceID)
        let bound = try XCTUnwrap(route.runRouteBindings.tabContextByConnectionID[connection])
        XCTAssertEqual(bound.routeOwnerIdentity, ObjectIdentifier(route))
        XCTAssertEqual(bound.promptText, "Exact canonical prompt")
        XCTAssertEqual(bound.activeAgentSessionID, f.endpoint.sessionID)
        XCTAssertEqual(bound.selection.selectedPaths, ["First.swift"])
        XCTAssertEqual(bound.worktreeBindings.map(\.worktreeID), ["first"])
        let canCommit = await route.canCommitPendingPolicy(receipt, token: installed.token)
        XCTAssertTrue(canCommit)
        let coordinator = try XCTUnwrap(route.coordinator)
        let routing = await coordinator.snapshot()
        let registration = try XCTUnwrap(routing.connections.first { $0.registration.connectionID == connection }?.registration)
        let routed = try await coordinator.resolveReadContext(connection: registration)
        XCTAssertEqual(routed.context, DomainContextIdentity(workspaceID: f.endpoint.workspaceID, contextID: session.tabID))
        XCTAssertEqual(routed.bindingKind, .runScoped(runID: runID))

        let staleRollback = route.rollbackPendingPolicy(original, token: installed.token, clientName: clientName)
        XCTAssertEqual(staleRollback, .supersededBySameConnection)
        await network.cleanupRunRoutingState(ownedBy: original)
        XCTAssertEqual(route.runRouteBindings.connectionID(forRunID: runID), connection)
        XCTAssertEqual(route.runRouteBindings.connectionID(forRunID: secondRunID), secondConnection)
        let otherRegistration = try XCTUnwrap(routing.connections.first { $0.registration.connectionID == secondConnection }?.registration)
        let otherContext = try await coordinator.resolveReadContext(connection: otherRegistration)
        XCTAssertEqual(otherContext.context, DomainContextIdentity(workspaceID: f.endpoint.workspaceID, contextID: secondTabID))
        XCTAssertEqual(otherContext.bindingKind, .runScoped(runID: secondRunID))

        let current = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let snapshot = try XCTUnwrap(current)
        var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let carrier = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == session.tabID }))
        workspace.composeTabs[carrier].activeAgentSessionID = UUID()
        let result = try await authority.replaceWorkingFailClosed(
            workspace, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertEqual(result.disposition, .applied)
        let canCommitAfterReplacement = await route.canCommitPendingPolicy(receipt, token: installed.token)
        XCTAssertFalse(canCommitAfterReplacement)
        XCTAssertEqual(route.rollbackPendingPolicy(receipt, token: installed.token, clientName: nil), .restored)
        XCTAssertNil(route.runRouteBindings.tabContextByConnectionID[connection])
        XCTAssertNil(route.runRouteBindings.connectionID(forRunID: runID))
        let replacement = await route.installPendingPolicy(receipt, connectionID: UUID(), clientName: clientName, tabID: session.tabID)
        XCTAssertNil(replacement)
        await network.cleanupRunRoutingState(ownedBy: receipt)
        let stillAdmitted = await route.canCommitPendingPolicy(secondReceipt, token: secondToken)
        XCTAssertTrue(stillAdmitted)
        XCTAssertEqual(route.runRouteBindings.connectionID(forRunID: secondRunID), secondConnection)
    }

    func testHostInputAndProviderStartupUseCanonicalCarrierAcrossReadOverlay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderInput-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let selected = root.appendingPathComponent("canonical.txt")
        let other = root.appendingPathComponent("overlay.txt")
        for file in [selected, other] {
            try file.lastPathComponent.write(to: file, atomically: true, encoding: .utf8)
        }
        let (host, f, _, provider, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true, selectedFile: selected
        )
        let command = try host.scope.admit(session: f.session)
        let snapshot = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let canonical = try XCTUnwrap(snapshot)
        var overlay = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
        let index = try XCTUnwrap(overlay.composeTabs.firstIndex { $0.id == f.session.tabID })
        overlay.composeTabs[index].promptText = "Transient overlay prompt"
        overlay.composeTabs[index].selection = .init(selectedPaths: [other.path])
        let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(overlay), fileURL: canonical.document.fileURL)
        _ = await authority.store.registerReadDocument(document)

        let captured = try await f.runtime.commands.initialThreadInput(f.session, command)
        let input = try XCTUnwrap(captured)
        XCTAssertEqual(input.promptText, "Exact canonical prompt")
        XCTAssertEqual(input.selection.selectedPaths, [selected.path])

        let start = AgentRunStartOutcomeRecorder()
        _ = await host.startCanonicalRequest(command: command, message: "Start", options: .init(), outcome: start)
        XCTAssertTrue(start.outcome.didStart)
        try await routeScriptedHostProvider(f.session)
        await f.session.agentTask?.value
        let message = try XCTUnwrap(provider.promptedMessages.first?.userMessage)
        XCTAssertTrue(message.contains("Exact canonical prompt"))
        XCTAssertFalse(message.contains("Transient overlay prompt"))
        XCTAssertTrue(message.contains("canonical.txt *"), message)
        XCTAssertFalse(message.contains("overlay.txt *"), message)
    }

    func testHostInputCompositionRetainsCanonicalCaptureWithoutPresenterOrWriterRenewal() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
        )
        XCTAssertTrue(host.scope.linkExecution === f.runtime)
        let command = try host.scope.admit(session: f.session)
        let firstValue = try await f.runtime.commands.initialThreadInput(f.session, command)
        let first = try XCTUnwrap(firstValue)
        XCTAssertEqual(first.promptText, "Exact canonical prompt")
        XCTAssertEqual(first.workspace.workspacePaths, [])
        let initiallyCurrent = await first.workspace.validate()
        XCTAssertTrue(initiallyCurrent)
        do {
            _ = try await f.runtime.commands.initialThreadInput(f.session, nil)
            XCTFail("Canonical input must not elect a writer for a missing command")
        } catch {}

        let beforeValue = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let before = try XCTUnwrap(beforeValue)
        var document = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
        let index = try XCTUnwrap(document.composeTabs.firstIndex { $0.id == f.session.tabID })
        document.composeTabs[index].promptText = "New canonical request"
        let changed = try await authority.replaceWorkingFailClosed(
            document, fileURL: before.document.fileURL, expectedWorkspaceRevision: before.revisions.workingRevision
        )
        XCTAssertTrue(changed.disposition == .applied || changed.disposition == .unchanged || changed.disposition == .deduplicated)
        XCTAssertTrue(command.isCurrent, "Writer currency is distinct from captured context currency")
        let oldCurrent = await first.workspace.validate()
        XCTAssertFalse(oldCurrent)
        let secondValue = try await f.runtime.commands.initialThreadInput(f.session, command)
        let second = try XCTUnwrap(secondValue)
        XCTAssertEqual(second.promptText, "New canonical request")
        let oldAfterNewRead = await first.workspace.validate()
        XCTAssertFalse(oldAfterNewRead, "Reading a successor document cannot renew the first rendered input")

        host.scope.replaceSessions([:])
        host.scope.replaceSessions([f.session.tabID: f.session])
        do {
            _ = try await f.runtime.commands.inputWorkspace(f.session, command)
            XCTFail("Same-object writer reacquisition must not replace the supplied command")
        } catch {}
        XCTAssertFalse(second.workspace.isCurrent())
        XCTAssertTrue(try host.scope.admit(session: f.session).isCurrent)
    }

    func testHostInputAcceptsOriginalCreationCommandWithoutAuthorizingStartup() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true, canonicalInput: true
        )
        let allocation = AgentSessionCreationClaim(workspaceID: f.endpoint.workspaceID)
        f.session.beginPersistentBindingTransition()
        f.session.installPersistentSessionBinding(.init(
            tabID: f.session.tabID, sessionID: allocation.sessionID, workspaceID: f.endpoint.workspaceID
        ))
        let creation = try XCTUnwrap(f.session.acceptFreshCreation(allocation, workspaceID: f.endpoint.workspaceID))
        let command = try host.scope.admit(session: f.session, requirement: .creation(creation))
        let snapshotValue = await authority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
        let snapshot = try XCTUnwrap(snapshotValue)
        var document = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let index = try XCTUnwrap(document.composeTabs.firstIndex { $0.id == f.session.tabID })
        document.composeTabs[index].activeAgentSessionID = allocation.sessionID
        let publication = try await authority.replaceWorkingFailClosed(
            document, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertTrue(publication.disposition == .applied || publication.disposition == .unchanged || publication.disposition == .deduplicated)
        let inputValue = try await f.runtime.commands.initialThreadInput(f.session, command)
        let input = try XCTUnwrap(inputValue)
        XCTAssertEqual(input.promptText, "Exact canonical prompt")
        let valid = await input.workspace.validate()
        XCTAssertTrue(valid)
        XCTAssertFalse(f.session.permitsBoundOperationAndSave, "Carrier publication is not a required-save acknowledgement")
        XCTAssertThrowsError(try host.scope.admit(session: f.session))
        do {
            _ = try await host.captureStartupResources(for: command)
            XCTFail("Creation input capture must not manufacture restored provider-start authority")
        } catch {}
    }

    func testHostLaunchInputRetainsExactRequestAndRejectsReacquiredWriter() async throws {
        let (host, f, resources, _, _, _, _) = try await hostStartupFixture()
        let command = try host.scope.admit(session: f.session)
        let captured = try await resources.captureProviderLaunchInput(for: command)
        XCTAssertEqual(try captured.codexWorkspacePaths(for: f.session), .uniform(nil))
        XCTAssertNil(try captured.claudeWorkspacePath(for: f.session), "A canonical nil path remains nil, not a later visible workspace fallback")

        let gate = AutoWakeCatalogAuthorityGate()
        resources.test_beforeValidation = { _ = await gate.requirement() }
        let pending = Task { try await resources.captureProviderLaunchInput(for: command) }
        await gate.waitUntilEntered()
        host.scope.replaceSessions([:])
        host.scope.replaceSessions([f.session.tabID: f.session])
        await gate.open()
        do {
            _ = try await pending.value
            XCTFail("Capture must not adopt a successor writer for the same session object")
        } catch {}
        XCTAssertFalse(captured.isCurrent(for: f.session))
        XCTAssertThrowsError(try captured.codexWorkspacePaths(for: f.session))
        XCTAssertThrowsError(try captured.claudeWorkspacePath(for: f.session))
        XCTAssertTrue(try host.scope.admit(session: f.session).isCurrent, "Only a new explicit request may use the reacquired writer")
    }

    func testHostFreshCreationKeepsOriginAcrossCanonicalCarrierAndRequiredSave() async throws {
        for change in ["none", "rebase", "stop", "withdraw", "writer", "activation", "saveStop"] {
            let gate = AutoWakeCatalogAuthorityGate()
            let (host, f, _, _, activations, _, originalAuthority) = try await hostStartupFixture(
                canonicalWorkspace: true, commandWillExecute: { _ in
                    if change != "saveStop" { _ = await gate.requirement() }
                }
            )
            let session = f.session
            session.installPersistentSessionBinding(nil)
            if let runID = session.runID { session.clearRunID(ifCurrent: runID) }
            let target = AgentComposerSubmitTarget(
                tabID: session.tabID, route: .createAgentSessionFromSourceTab,
                expectedSourceTabSessionIdentity: ObjectIdentifier(session), expectedSourceAgentSessionID: nil,
                expectedPersistentBindingIdentity: nil, expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
                expectedRunState: .idle, expectedRunID: nil, expectedRunAttemptID: nil,
                expectedSubmissionToken: session.composerSubmissionToken, expectedInitialStartLocation: .local
            )
            guard case let .claimed(submission) = host.scope.submissions.claim(.init(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "new instruction"
            ), publishesPresentation: false) else { return XCTFail("Expected existing local creation claim") }
            defer { _ = host.scope.submissions.release(submission) }
            XCTAssertNotNil(session.composerStartCancellation, "Pending-start Stop precedes canonical publication")
            var writes = 0
            let originalSaver = host.scope.persistence.saver
            host.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                let saved = try await originalSaver(payload, workspace, count)
                if change == "saveStop" { _ = await gate.requirement() }
                return saved
            }
            let draft: ComposeTabState?
            if change == "rebase" {
                let captured = await originalAuthority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
                let original = try XCTUnwrap(captured)
                let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: original.document.documentBytes)
                draft = try XCTUnwrap(workspace.composeTabs.first { $0.id == session.tabID })
                session.initializeUnboundConversation(isForegroundDraft: true)
            } else {
                draft = nil
            }
            let pending = Task { try await host.prepareFreshCreation(submission: submission, draftCarrier: draft) }
            await gate.waitUntilEntered()
            let createdID = try XCTUnwrap(session.activeAgentSessionID)
            switch change {
            case "stop", "saveStop": session.stopState.invalidateScheduledStarts()
            case "withdraw":
                host.scope.submissions.captureSubmittedDraft(submission)
                XCTAssertTrue(submission.cancellation.withdraw(on: session))
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([session.tabID: session])
            case "activation": activations.receiveWorkspaceSwitchNotification(host.scope.persistence.composition?.workspace() as? WorkspaceModel)
            case "rebase":
                var peer = originalAuthority
                peer.commandWillExecuteForTesting = nil
                let captured = await peer.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
                let original = try XCTUnwrap(captured)
                var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: original.document.documentBytes)
                let unrelated = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id != session.tabID })
                workspace.composeTabs[unrelated].promptText = "Other chat saved while first Send was pending"
                let updated = try await peer.replaceWorkingFailClosed(
                    workspace, fileURL: original.document.fileURL, expectedWorkspaceRevision: original.revisions.workingRevision
                )
                XCTAssertEqual(updated.disposition, .applied)
            default: break
            }
            await gate.open()
            let shouldAdmitStart = ["none", "rebase"].contains(change)
            do {
                let prepared = try await pending.value
                let restored = prepared.command
                XCTAssertTrue(shouldAdmitStart, change)
                XCTAssertTrue(prepared.stopFence.permitsStart(of: session))
                XCTAssertTrue(restored.isCurrent)
                XCTAssertEqual(restored.writer.identity.sessionID, createdID)
                let resources = try await host.captureStartupResources(for: restored)
                XCTAssertEqual(resources.origin.identity, restored.identity)
                XCTAssertTrue(resources.isCurrent)
                _ = try host.makeStartupEnvironment(resources: resources)
            } catch {
                XCTAssertFalse(shouldAdmitStart, "Current creation must return the actual durable writer: \(error)")
            }
            let capturedSnapshot = await originalAuthority.canonicalWorkspaceSnapshot(f.endpoint.workspaceID)
            let snapshot = try XCTUnwrap(capturedSnapshot)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            XCTAssertEqual(
                workspace.composeTabs.first(where: { $0.id == session.tabID })?.activeAgentSessionID,
                createdID,
                "The submitted carrier CAS is not rolled back or replayed after invalidation"
            )
            let saved = shouldAdmitStart || ["withdraw", "saveStop"].contains(change)
            XCTAssertEqual(writes, saved ? 1 : 0, change)
            XCTAssertEqual(session.permitsBoundOperationAndSave, saved, change)
            XCTAssertNil(session.activeRunOwnership, "Carrier and save receipts never launch a provider")
            if change == "withdraw" { XCTAssertEqual(session.draftText, "new instruction") }
            if change == "rebase" {
                XCTAssertEqual(
                    workspace.composeTabs.first { $0.id != session.tabID }?.promptText,
                    "Other chat saved while first Send was pending"
                )
            }
            if change == "none" {
                var displaced = workspace
                let index = try XCTUnwrap(displaced.composeTabs.firstIndex(where: { $0.id == session.tabID }))
                displaced.composeTabs[index].activeAgentSessionID = UUID()
                let changed = try await originalAuthority.replaceWorkingFailClosed(
                    displaced, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
                )
                XCTAssertTrue(changed.disposition == .applied || changed.disposition == .unchanged || changed.disposition == .deduplicated)
                do {
                    _ = try await host.captureStartupResources(for: host.scope.admit(session: session))
                    XCTFail("A current writer must not consume a successor carrier's context")
                } catch {}
                XCTAssertTrue(host.scope.submissions.release(submission))
                let drain = host.beginRetirement(adapters: .live(
                    managedInput: .messageInput(f.scope), selfCompact: .selfCompact(f.runtime), finishProvider: { _ in }
                ))
                drain.attemptRecovery()
                let outcome = await drain.wait(until: .now.advanced(by: .seconds(2)))
                XCTAssertEqual(outcome, .released)
                XCTAssertTrue(host.workspaceActivation?.isReleased == true)
                XCTAssertTrue(host.route.isClosing)
            }
        }
    }

    func testRestoredWorktreeAdmissionUsesExactCanonicalHostWithoutPresenter() async throws {
        let (host, f, _, _, _, _, authority) = try await hostStartupFixture(
            canonicalWorkspace: true, boundCanonicalCarrier: true
        )
        host.scope.worktrees.captureResources = { _ in
            XCTFail("The canonical writer must not consult a presenting worktree adapter")
            return nil
        }
        let command = try host.scope.admit(session: f.session)
        let captured = MCPWorktreeToolProvider.ExecutionAdmission(command)
        let admission = try await captured.resolve()
        XCTAssertEqual(admission.command.identity, command.identity)
        try admission.requireCurrent()

        let current = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let snapshot = try XCTUnwrap(current)
        var changed = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        var overlayWorkspace = changed
        overlayWorkspace.customStoragePath = snapshot.document.fileURL.deletingLastPathComponent()
            .appendingPathComponent("routing-only-storage")
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlayWorkspace), fileURL: snapshot.document.fileURL
        )
        _ = await authority.store.registerReadDocument(overlayDocument)
        let overlayAdmission = try await captured.resolve()
        XCTAssertEqual(overlayAdmission.resources.storageDirectory, changed.customStoragePath)
        let validatePlacement = try XCTUnwrap(admission.resources.validatePlacement)
        try await validatePlacement()

        let index = try XCTUnwrap(changed.composeTabs.firstIndex(where: { $0.id == f.session.tabID }))
        changed.composeTabs[index].promptText = "Unrelated to execution placement"
        let result = try await authority.replaceWorkingFailClosed(
            changed, fileURL: snapshot.document.fileURL, expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertEqual(result.disposition, .applied)
        try await validatePlacement()
        let afterPromptEdit = try await captured.resolve()
        XCTAssertEqual(afterPromptEdit.command.identity, command.identity)

        let latest = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        let edited = try XCTUnwrap(latest)
        changed.composeTabs[index].activeAgentSessionID = UUID()
        do {
            try await MCPWorktreeToolProvider.commitAfterBindingAuthorization(
                validatePlacement: validatePlacement,
                revalidateAuthority: {
                    let displaced = try await authority.replaceWorkingFailClosed(
                        changed, fileURL: edited.document.fileURL, expectedWorkspaceRevision: edited.revisions.workingRevision
                    )
                    XCTAssertEqual(displaced.disposition, .applied)
                    XCTAssertTrue(command.isCurrent, "The old writer can still exist while canonical placement changes")
                },
                commit: { XCTFail("A captured worktree operation must not commit against a successor carrier") }
            )
            XCTFail("Expected placement to be refused before effects")
        } catch let refusal as DomainMutationRefusedBeforeEffects {
            guard case AgentSessionWorktreeRuntime.TransitionError.stale = refusal.underlying else {
                return XCTFail("Expected placement to be stale after authorization suspended: \(refusal.underlying)")
            }
        }
        do {
            _ = try await captured.resolve()
            XCTFail("An MCP admission captured before authorization must not follow a successor carrier")
        } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}
        XCTAssertTrue(f.session.worktreeBindings.isEmpty)
    }

    func testHostStartupRevalidatesAsyncResourceAdmissionAndContinuationStop() async throws {
        for (change, heldAdmission) in [("context", 1), ("context", 2), ("activation", 2), ("writer", 2), ("worktree", 2), ("stop", 2), ("cancel", 2), ("continuationStop", 2)] {
            let (host, f, resources, provider, activations, changeContext, _) = try await hostStartupFixture()
            let gate = AutoWakeCatalogAuthorityGate()
            var admissions = 0
            resources.test_beforeValidation = {
                admissions += 1
                if admissions == heldAdmission { _ = await gate.requirement() }
            }
            let environment = try host.makeStartupEnvironment(resources: resources)
            let launch = try host.makeStartupLaunch(resources: resources)
            let task = Task {
                if change == "continuationStop" {
                    await host.scope.continuation.startFollowUp(session: f.session, instruction: .providerOnly("Held continuation"), launch: launch)
                } else {
                    _ = await host.scope.startup.start(
                        session: f.session, initialMessage: "Held startup",
                        claudeCoordinator: host.claudeCoordinator, links: f.runtime, environment: environment
                    )
                }
            }
            await gate.waitUntilEntered()
            switch change {
            case "activation": activations.receiveWorkspaceSwitchNotification(f.scope.persistence.composition?.workspace() as? WorkspaceModel)
            case "context": try await changeContext()
            case "writer":
                host.scope.replaceSessions([:])
                host.scope.replaceSessions([f.session.tabID: f.session])
            case "worktree":
                f.session.worktreeBindings = [.init(
                    id: "primary", repositoryID: "repo", repoKey: "repo", logicalRootPath: "/tmp/host-logical",
                    logicalRootName: "Project", worktreeID: "replacement", worktreeRootPath: "/tmp/host-replacement", source: "test"
                )]
            case "cancel": task.cancel()
            default: f.session.stopState.invalidateScheduledStarts()
            }
            await gate.open()
            await task.value
            XCTAssertEqual(admissions, heldAdmission, change)
            XCTAssertEqual(provider.supportCallCount, 0, change)
            XCTAssertTrue(provider.promptedMessages.isEmpty, change)
            XCTAssertNil(f.session.activeRunOwnership, change)
        }
    }

    func testPausedPeriodicPreparationCannotCancelSuccessorOnLateRefusal() async throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let successorID = UUID()
        let f = try fixture(initialThreadInput: { session in
            let original = try XCTUnwrap(session.oversight.pendingAutoWake)
            settings.setAutomaticWakesPaused(true, commit: false)
            XCTAssertNil(session.oversight.pendingAutoWake)
            settings.setAutomaticWakesPaused(false, commit: false)
            session.oversight.pendingAutoWake = .init(
                wakeID: successorID, observerEndpoint: original.observerEndpoint,
                queueEpoch: nil, queueRevision: 0, wakeFingerprint: nil, admissionBasis: .manual,
                attemptedFingerprint: nil, physicalOutcome: .notAttempted, phase: .preparingDispatch, task: nil
            )
            return nil
        })
        f.session.pendingHandoff = .init(payload: "carrier", createdAt: Date(), providerSwitchDelivery: .ready)
        let original = AgentSessionLinkAutoWakeAttempt(
            wakeID: UUID(), observerEndpoint: f.endpoint, queueEpoch: nil, queueRevision: 0,
            wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .scheduled, task: nil
        )
        f.session.oversight.pendingAutoWake = original
        await f.runtime.agentSessionLinkRunPeriodicAttempt(original, session: f.session)
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.wakeID, successorID)
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
    }

    func testWindowFreeSendPersistsBeforeStartAndRetainsDeliveryWhenStopWinsAfterWrite() async throws {
        for stopAfterWrite in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9Send-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let workspace = WorkspaceModel(name: "Runtime send", repoPaths: [], customStoragePath: root)
            var starts = 0
            let f = try fixture(workspace: workspace, start: { session, text, outcome in
                let saved = try? await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
                XCTAssertEqual(saved?.effectiveItemCount, 1, "A real durable row must precede provider dispatch")
                XCTAssertTrue(text.contains("An attributed durable instruction"))
                starts += 1
                outcome?.recordAccepted()
            })
            let session = f.session
            f.scope.persistence.saver = { payload, workspace, count in
                let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                if stopAfterWrite { session.stopState.invalidateScheduledStarts() }
                return url
            }
            let result = await f.runtime.agentSessionLinkPerformSend(to: candidate(f), request: request(f), liveness: {
                .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }, commitAuthorization: { .committed })
            guard case let .delivered(delivery) = result else { return XCTFail("Durable acceptance must survive a later dispatch refusal: \(result)") }
            XCTAssertEqual(delivery.deliveryState, stopAfterWrite ? .persisted : .runStarted)
            XCTAssertEqual(starts, stopAfterWrite ? 0 : 1)
            XCTAssertEqual(f.session.items.count, 1)
            XCTAssertEqual(f.session.items.first?.dispatchedProviderText == nil, stopAfterWrite)
            XCTAssertNil(f.session.activeComposerSubmitAttempt)
            XCTAssertNil(f.scope.persistence.presentation)
            f.session.saveDebounceTask?.cancel()
            try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: workspace.id).get()
        }
    }

    func testWindowFreeClaudeWakeCompactionReservesOnceWithoutPayingTheWake() async throws {
        for behavior in ["verified", "unverified", "stop", "automatic"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeWakeCompact-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let workspace = WorkspaceModel(name: "Claude wake maintenance", repoPaths: [], customStoragePath: root)
            let conversation = "monitor-native-session"
            var starts: [String] = []
            let f = try fixture(workspace: workspace, start: { session, text, outcome in
                starts.append(text)
                let saved = try? await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
                XCTAssertEqual(saved?.claudeWakeCompactionSpentConversation, conversation)
                XCTAssertEqual(saved?.effectiveItemCount, 0, "Maintenance must not record a user turn or a delivered lane update")
                outcome?.recordAccepted()
                outcome?.claudeWakeCompactionTask = Task { @MainActor [weak outcome] in
                    await Task.yield()
                    XCTAssertNotNil(session.activeComposerSubmitAttempt, "Start acceptance cannot release the native producer's composer claim")
                    outcome?.claudeWakeCompactionVerified = behavior == "verified"
                    session.invalidateClaudeWakeUsage()
                }
            })
            let session = f.session
            session.selectedAgent = .claudeCode
            session.providerSessionID = conversation
            session.claudeController = MonitorFakeNativeController()
            session.runState = .completed
            _ = f.scope.usage.ingestNonCodexUsageReport(
                promptTokens: nil, completionTokens: nil, contextUsedTokens: 850_000,
                modelContextWindow: 900_000, session: session
            )
            let lane = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
            f.scope.persistence.saver = { payload, workspace, count in
                let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                if behavior == "stop" { session.stopState.invalidateScheduledStarts() }
                return url
            }
            if behavior == "automatic" {
                f.runtime.agentSessionLinkPublishPromptInventory(
                    AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1, targetCount: 1),
                    to: f.endpoint
                )
                session.oversight.autoWakeOnUpdates = true
                f.runtime.agentSessionLinkPublishPassiveStatusNotices(lane, to: f.endpoint)
                let task = try XCTUnwrap(session.oversight.pendingAutoWake?.task)
                await task.value
                // The automatic producer must survive acquiring its own composer
                // claim. An unverified compact then withholds the user turn.
                let replacement = session.oversight.pendingAutoWake?.task
                replacement?.cancel()
                await replacement?.value
                XCTAssertNil(replacement)
                XCTAssertEqual(starts, ["/compact"])
                XCTAssertNil(session.activeComposerSubmitAttempt)
                session.saveDebounceTask?.cancel()
                continue
            }
            f.runtime.agentSessionLinkPublishPassiveStatusNotices(lane, to: f.endpoint)
            session.oversight.autoWakeOnUpdates = true
            let attempt = AgentSessionLinkAutoWakeAttempt(
                wakeID: UUID(), observerEndpoint: f.endpoint, queueEpoch: lane.queueEpoch,
                queueRevision: lane.queueRevision, wakeFingerprint: lane.wakeEligibilityFingerprint,
                admissionBasis: .routineStatusOrOverflow, attemptedFingerprint: nil,
                physicalOutcome: .notAttempted, phase: .scheduled, task: nil
            )
            session.oversight.pendingAutoWake = attempt
            let before = f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]
            let result = await f.runtime.agentSessionLinkPrepareClaudeWake(attempt, session: session)
            switch (behavior, result) {
            case ("verified", .recheckAfterCompaction), ("unverified", .withholdWake), ("stop", .withholdWake): break
            default: XCTFail("Unexpected maintenance disposition for \(behavior)")
            }
            XCTAssertEqual(starts, behavior == "stop" ? [] : ["/compact"])
            XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], before)
            XCTAssertEqual(session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
            XCTAssertTrue(session.items.isEmpty)
            XCTAssertNil(session.activeComposerSubmitAttempt)
            _ = f.scope.usage.ingestNonCodexUsageReport(
                promptTokens: nil, completionTokens: nil, contextUsedTokens: 890_000,
                modelContextWindow: 900_000, session: session
            )
            if case .unchanged = await f.runtime.agentSessionLinkPrepareClaudeWake(attempt, session: session) {} else {
                XCTFail("Another high reading must not mint another command")
            }
            XCTAssertEqual(starts.count, behavior == "stop" ? 0 : 1)
            session.saveDebounceTask?.cancel()
        }
    }

    func testWindowFreePartialSendWriteRequiresDurableCompensationAndRestoresAnchors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9SendRollback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceModel(name: "Runtime rollback", repoPaths: [], customStoragePath: root)
        let f = try fixture(workspace: workspace)
        var writes = 0
        f.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            let url = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            if writes == 1 { throw NSError(domain: "M9AfterDisk", code: 1) }
            return url
        }
        let result = await f.runtime.agentSessionLinkPerformSend(to: candidate(f), request: request(f), liveness: {
            .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
        }, commitAuthorization: { .committed })
        guard case .blocked(.persistenceFailed) = result else { return XCTFail("A confirmed compensating write, not the first error, proves refusal: \(result)") }
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(f.session.items.isEmpty)
        XCTAssertTrue(f.session.pendingTurnRuntimeAnchors.isEmpty)
        XCTAssertNil(f.session.activeComposerSubmitAttempt)
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: f.endpoint.sessionID, for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 0)
        f.session.saveDebounceTask?.cancel()
    }

    func testRetiredRuntimeKeepsAlreadyDurableRetryDeliveredAndReleasesClaim() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9RetiredSend-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceModel(name: "Retired send", repoPaths: [], customStoragePath: root)
        let f = try fixture(workspace: workspace)
        let item = AgentChatItem.user("Already accepted", sequenceIndex: 0)
        f.session.appendItem(item)
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: workspace.id).get()
        let target = try XCTUnwrap(f.runtime.makeComposerSubmitTarget(tabID: f.session.tabID, session: f.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        let claim = try XCTUnwrap(f.runtime.claimComposerSubmitAttempt(attempt))
        f.scope.beginRetirement()
        XCTAssertFalse(f.scope.releaseWriterClaimsAfterDrain(), "An admitted send claim is still owned work")
        XCTAssertTrue(f.runtime.releaseComposerSubmitClaim(claim))
        XCTAssertTrue(f.scope.releaseWriterClaimsAfterDrain())
        let result = await f.runtime.startPersistedNoncomposerTurn(
            session: f.session, tabID: f.session.tabID, claim: claim, savedItemID: item.id,
            acceptedAt: item.timestamp, providerMessage: "Already accepted", stopFence: .init(session: f.session),
            dispatchIsCurrent: { true }
        )
        guard case let .delivered(receipt) = result else { return XCTFail("An accepted row cannot become undelivered after owner retirement") }
        XCTAssertEqual(receipt.deliveryState, .persisted)
        XCTAssertEqual(receipt.targetItemID, item.id)
        XCTAssertNil(f.session.activeComposerSubmitAttempt)
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: f.endpoint.sessionID, for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 1)
    }

    func testWindowFreeTurnTimingRollbackRestoresPriorFooterAnchorAndElapsedTimer() throws {
        let f = try fixture()
        let original = AgentChatItem.user("Original", sequenceIndex: 0)
        let response = AgentChatItem(kind: .assistant, text: "Original reply", sequenceIndex: 1)
        let baseline = Date(timeIntervalSince1970: 1)
        f.session.setItemsSilently([original, response], reason: .persistedSessionHydration)
        f.session.runState = .running
        f.session.activeAgentRunStartedAt = baseline
        let anchor = AgentTabSession.AgentTurnRuntimeAnchor(userItemID: original.id, userSequenceIndex: 0, startedAt: baseline)
        f.session.pendingTurnRuntimeAnchors = [anchor]
        let optimistic = AgentChatItem.user("Not dispatched", sequenceIndex: 2)
        let rollback = f.scope.turnTiming.recordAgentTurnUserAnchor(for: f.session, userItem: optimistic)
        f.session.appendItem(optimistic)
        XCTAssertNotNil(f.session.agentMessageRuntimeFootersByItemID[response.id])
        XCTAssertEqual(f.session.activeAgentRunStartedAt, optimistic.timestamp)
        _ = f.session.removeItem(at: 2)
        f.scope.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: f.session)
        XCTAssertNil(f.session.agentMessageRuntimeFootersByItemID[response.id])
        XCTAssertEqual(f.session.pendingTurnRuntimeAnchors.map(\.userItemID), [original.id])
        XCTAssertEqual(f.session.activeAgentRunStartedAt, baseline)
    }

    func testWindowFreeSendAuthorizationRefusalOrRebindHasNoDurableEffects() async throws {
        for rebind in [false, true] {
            let workspace = WorkspaceModel(name: "Admission only", repoPaths: [])
            let f = try fixture(workspace: workspace)
            var writes = 0
            f.scope.persistence.saver = { _, _, _ in writes += 1
                throw CancellationError()
            }
            var commits = 0
            let result = await f.runtime.agentSessionLinkPerformSend(to: candidate(f), request: request(f), liveness: {
                .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }, commitAuthorization: {
                commits += 1
                if rebind {
                    f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.endpoint.sessionID, workspaceID: workspace.id))
                    return .committed
                }
                return .managementRevoked
            })
            guard case let .blocked(reason) = result else { return XCTFail("Rebind/revocation must refuse before a row: \(result)") }
            XCTAssertEqual(commits, 1)
            XCTAssertEqual(reason, rebind ? .endpointPostSession : .managementRevoked)
            XCTAssertEqual(writes, 0)
            XCTAssertTrue(f.session.items.isEmpty)
            XCTAssertTrue(f.session.pendingTurnRuntimeAnchors.isEmpty)
            XCTAssertNil(f.session.activeComposerSubmitAttempt)
        }
    }

    func testRuntimeCancellationSeparatesInternalLifecycleFromExplicitStopWithoutPresentation() async throws {
        let cases: [(DomainAgentRunCancellationIntent, AgentModeRunService.CancellationOrigin, Bool, Bool)] = [
            (.runtimeShutdown, .internalLifecycle, false, false), (.userStop, .internalLifecycle, false, false),
            (.userStop, .explicitStop, true, false), (.userStop, .explicitStop, true, true)
        ]
        for (intent, origin, withdraws, replacesObject) in cases {
            var endpointReads = 0
            let f = try fixture(onEndpointRead: { endpointReads += 1 })
            let interactions = f.scope.interactions(routeID: f.endpoint.windowID, approvalStore: ApplyEditsApprovalStore())
            let owner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: f.endpoint.workspaceID, binding: XCTUnwrap(f.session.persistentSessionBindingIdentity))
            f.session.oracleBackgroundOwner = owner
            defer { try? OracleBackgroundInvocationRegistry.shared.remove(owner) }
            f.session.mcpFollowUpRunPending = true
            let startFence = AgentRunStartStopFence(session: f.session)
            let explicitGeneration = f.session.stopState.explicitStopGeneration
            let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
            let waitID = UUID()
            let installed = expectation(description: "Runtime instruction cancellation capability")
            let waiter = Task { @MainActor in
                try await withCheckedThrowingContinuation { continuation in
                    f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                    f.session.waitingPrompt = "Continue?"
                    installed.fulfill()
                }
            }
            await fulfillment(of: [installed], timeout: 3)
            let replacement = AgentTabSession(tabID: f.session.tabID)
            try replacement.installPersistentSessionBinding(XCTUnwrap(f.session.persistentSessionBindingIdentity))
            replacement.mcpFollowUpRunPending = true
            let replacementStop = replacement.stopState.explicitStopGeneration
            if replacesObject { f.scope.replaceSessions([replacement.tabID: replacement]) }
            endpointReads = 0
            XCTAssertNil(interactions.prepareRunCancellation(session: f.session, intent: intent, origin: origin, links: f.runtime))
            if replacesObject {
                XCTAssertEqual(endpointReads, 0, "Stale Stop may not resolve a replacement's endpoint, even with equal binding values")
                XCTAssertEqual(replacement.stopState.cancellationCount, 0)
                XCTAssertEqual(replacement.stopState.explicitStopGeneration, replacementStop)
                XCTAssertTrue(replacement.mcpFollowUpRunPending)
            }
            do { _ = try await waiter.value
                XCTFail("Cancellation must settle the original instruction waiter")
            } catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertFalse(startFence.permitsStart(of: f.session))
            XCTAssertEqual(f.session.stopState.cancellationCount, 1)
            XCTAssertEqual(f.session.stopState.explicitStopGeneration != explicitGeneration, withdraws)
            XCTAssertEqual(f.session.mcpFollowUpRunPending, !withdraws)
            XCTAssertEqual(OracleBackgroundInvocationRegistry.shared.admissionIsClosed(for: owner), withdraws)
            XCTAssertNil(f.session.instructionContinuation)
            XCTAssertNil(f.session.instructionWaitID)
            XCTAssertNil(f.session.waitingPrompt)
            await f.session.oracleBackgroundDrain?.value
        }
    }

    func testRuntimeStopJoinsOracleCleanupAndRetainsOriginalScopeWithoutPresentation() async throws {
        var f: Fixture? = try fixture()
        let session = try XCTUnwrap(f?.session)
        let links = try XCTUnwrap(f?.runtime)
        let interactions = try XCTUnwrap(f?.scope).interactions(routeID: 401, approvalStore: ApplyEditsApprovalStore())
        weak let scope = f?.scope
        let owner = try OracleBackgroundInvocationRegistry.Owner(workspaceID: XCTUnwrap(f?.endpoint.workspaceID), binding: XCTUnwrap(session.persistentSessionBindingIdentity))
        session.oracleBackgroundOwner = owner
        let registry = OracleBackgroundInvocationRegistry.shared
        let entered = expectation(description: "Oracle preparation owns an outstanding effect")
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        let request = Task {
            try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { @MainActor _ in
                await withCheckedContinuation { continuation in
                    release = continuation
                    entered.fulfill()
                }
                try Task.checkCancellation()
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        interactions.prepareRunCancellation(session: session, intent: .userStop, origin: .explicitStop, links: links)
        XCTAssertTrue(registry.admissionIsClosed(for: owner))
        XCTAssertFalse(registry.isDrained(owner), "A Stop request is not a cleanup acknowledgment")
        let joining = expectation(description: "Runtime joins the original Oracle effect")
        var drainFinished = false
        let drain = Task {
            joining.fulfill()
            let result = await interactions.awaitOracleBackgroundDrain(for: session, timeout: 3)
            drainFinished = true
            return result
        }
        await fulfillment(of: [joining], timeout: 3)
        f = nil
        XCTAssertNotNil(scope)
        XCTAssertFalse(drainFinished)
        release?.resume()
        release = nil
        let drained = await drain.value
        XCTAssertTrue(drained)
        do { _ = try await request.value
            XCTFail("Stopped preparation must not publish a receipt")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(registry.isDrained(owner))
        XCTAssertNil(scope, "The joined operation releases its scope without a presenter")
        try registry.remove(owner)
    }

    func testWindowFreeInstructionResumeAccountsOriginAndAcknowledgesAfterSingleDelivery() async throws {
        for origin in [UserInstructionResponse.Origin.user, .laneUpdateAutoWake(wakeID: UUID())] {
            var available = true
            let f = try fixture(isAvailable: { available })
            f.session.selectedAgent = .claudeCode
            _ = f.scope.usage.startNonCodexTurnAccountingIfNeeded(for: f.session, initialMessage: "")
            f.runtime.agentSessionLinkPublishPromptInventory(
                AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1),
                to: f.endpoint
            )
            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
            let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
            let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
            let waitID = UUID()
            let installed = expectation(description: "Instruction continuation installed before response")
            let response = Task { @MainActor in
                try await withCheckedThrowingContinuation { continuation in
                    f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                    f.session.waitingPrompt = "Continue?"
                    f.session.runState = .waitingForUser
                    installed.fulfill()
                }
            }
            await fulfillment(of: [installed], timeout: 3)
            let baseText = "Exact provider input including the rendered supplement"
            let proof = origin == .user ? nil : await AgentSessionLinkProviderInputRelease.prove(claim, readProof: { _ in false })
            let text = proof == nil ? baseText : AgentSessionLinkPromptComposer.decorated(baseText, with: claim)
            let attachment = f.scope.presentation.attach(f.session, presenter: TestAgentSessionPresenter(
                binding: { _ in
                    XCTAssertFalse(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim), "Receipt precedes optional presentation")
                    available = false
                }
            ))
            XCTAssertTrue(f.runtime.resumeWaitingInstructionContinuation(
                command: command, waitID: waitID, providerText: baseText, claim: claim, origin: origin,
                inputProof: proof, undecoratedProviderText: proof == nil ? nil : baseText
            ))
            XCTAssertFalse(available, "Presentation ran only after the delivery and receipt")
            f.scope.presentation.detach(attachment)
            available = true
            XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Duplicate", claim: claim, origin: origin))
            if f.session.instructionContinuation != nil { AgentSessionInteractionRuntime.cancelPendingInstruction(for: f.session) }
            let delivered = try await response.value
            XCTAssertEqual(delivered.text, text)
            XCTAssertEqual(delivered.origin, origin)
            XCTAssertNil(f.session.instructionWaitID)
            XCTAssertNil(f.session.waitingPrompt)
            XCTAssertEqual(f.session.runState, .running)
            let tokens = AgentSessionUsageRuntime.estimateRuntimeTokens(for: text)
            XCTAssertEqual(f.session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, origin == .user ? tokens : 0)
            XCTAssertEqual(f.session.activeNonCodexTurnTokenAccumulator?.estimatedToolInputTokens, origin == .user ? 0 : tokens)
            XCTAssertNil(f.session.lastUserMessageAt)
            XCTAssertFalse(f.session.items.contains { $0.kind == .user })
            XCTAssertNil(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: .headlessRun(runID: UUID())))
        }
    }

    func testInstructionResumeRefusesReplacementAndUnavailableOwnerWithoutConsumingContinuation() async throws {
        var available = true
        let f = try fixture(isAvailable: { available })
        let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
        let waitID = UUID()
        let installed = expectation(description: "Original wait is installed")
        let response = Task { @MainActor in
            try await withCheckedThrowingContinuation { continuation in
                f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                f.session.runState = .waitingForUser
                installed.fulfill()
            }
        }
        await fulfillment(of: [installed], timeout: 3)
        available = false
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Unavailable", claim: nil, origin: .user))
        XCTAssertNotNil(f.session.instructionContinuation)
        available = true
        let replacement = AgentTabSession(tabID: f.session.tabID)
        replacement.installPersistentSessionBinding(.init(tabID: replacement.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        f.scope.replaceSessions([replacement.tabID: replacement])
        XCTAssertFalse(f.runtime.ownsSession(f.session))
        XCTAssertTrue(f.runtime.ownsSession(replacement))
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(command: command, waitID: waitID, providerText: "Stale", claim: nil, origin: .user))
        XCTAssertNotNil(f.session.instructionContinuation)
        XCTAssertNil(replacement.instructionContinuation)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: f.session)
        guard case let .failure(error) = await response.result, error is CancellationError else {
            return XCTFail("Only the original cancellation owner may settle the refused continuation")
        }
        XCTAssertNil(f.session.instructionContinuation)
    }

    func testWindowFreeInstructionProofRefusalLeavesWakeClaimAndWaiterUnconsumed() async throws {
        let f = try fixture()
        f.session.selectedAgent = .claudeCode
        let inventory = AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1)
        f.runtime.agentSessionLinkPublishPromptInventory(.init(
            observerSessionID: inventory.observerSessionID, linkSetRevision: inventory.linkSetRevision,
            items: inventory.items.map {
                .init(
                    targetSessionID: $0.targetSessionID,
                    displayName: $0.displayName,
                    capabilityNames: $0.capabilityNames + ["manage"],
                    reference: $0.reference
                )
            }
        ), to: f.endpoint)
        f.session.runState = .running
        // This exercises the continuation handoff, not wake scheduling. Reserve a real wake-family
        // claim without admitting an asynchronous producer that could consume it first.
        let wakeID = UUID()
        let baseline = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        let entry = try XCTUnwrap(baseline.entries.first)
        let metadata = AgentSessionLinkPassiveStatusNotices.ManagedMetadata(.init(
            sessionID: entry.targetSessionID, displayName: entry.displayName, providerDisplayName: nil,
            status: .idle, board: .empty, idleForSend: true, pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 0)
        ))
        let managedEntry = AgentSessionLinkPassiveStatusNotices.PendingEntry(
            reference: entry.reference, targetEndpoint: entry.targetEndpoint, targetSessionID: entry.targetSessionID,
            displayName: entry.displayName, fromStatus: entry.fromStatus, toStatus: entry.toStatus,
            observedAt: entry.observedAt, idleForSend: entry.idleForSend,
            changeSequence: entry.changeSequence, edgeSequence: entry.edgeSequence, managedMetadata: metadata
        )
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(.init(
            observerEndpoint: f.endpoint, queueEpoch: baseline.queueEpoch, queueRevision: baseline.queueRevision,
            linkSetRevision: baseline.linkSetRevision, isEnabled: true, isDeliverable: true, entries: [managedEntry],
            unacknowledgedOverflowCount: 0, overflowProduced: 0, autoWakeLanes: baseline.autoWakeLanes
        ), to: f.endpoint)
        let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertNotNil(claim.passive)
        XCTAssertTrue(claim.dispatchID.isAutoWakeFamily)
        XCTAssertFalse(claim.managedMetadataRequirements.isEmpty)
        let proof = await AgentSessionLinkProviderInputRelease.prove(claim, readProof: { _ in false })
        let command = try XCTUnwrap(f.runtime.instructionCommand(for: f.session))
        let waitID = UUID()
        let installed = expectation(description: "Original wait before late proof refusal")
        let response = Task { @MainActor in
            try await withCheckedThrowingContinuation { continuation in
                f.runtime.test_installInstructionWait(command: command, waitID: waitID, continuation: continuation)
                f.session.runState = .waitingForUser
                installed.fulfill()
            }
        }
        await fulfillment(of: [installed], timeout: 3)
        let notices = f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]
        XCTAssertFalse(f.runtime.resumeWaitingInstructionContinuation(
            command: command, waitID: waitID, providerText: "Must not send", claim: claim,
            origin: .laneUpdateAutoWake(wakeID: wakeID), inputProof: proof, undecoratedProviderText: "Undecorated"
        ))
        XCTAssertEqual(f.session.instructionWaitID, waitID)
        XCTAssertNotNil(f.session.instructionContinuation)
        XCTAssertTrue(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim))
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], notices)
        XCTAssertTrue(f.session.items.isEmpty)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: f.session)
        guard case let .failure(error) = await response.result, error is CancellationError else {
            return XCTFail("Refused handoff must leave settlement to cancellation")
        }
        f.session.oversight.pendingAutoWake = nil
    }

    func testWindowFreeInventoryHoldsAndClaimsRetainOneOwnerWithoutPresentation() throws {
        let f = try fixture()
        func inventory(_ revision: UInt64) -> AgentSessionLinkPromptInventory {
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: revision)
        }
        f.runtime.agentSessionLinkPublishPromptInventory(inventory(1), to: f.endpoint)
        let a = f.runtime.agentSessionLinkWithholdPromptInventory(for: f.endpoint)
        let b = f.runtime.agentSessionLinkWithholdPromptInventory(for: f.endpoint)
        f.runtime.agentSessionLinkReleasePromptInventoryHold(a, for: f.endpoint, publishing: inventory(3))
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: f.session))
        f.runtime.agentSessionLinkPublishPromptInventory(inventory(2), to: f.endpoint)
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: f.session))
        f.runtime.agentSessionLinkReleasePromptInventoryHold(b, for: f.endpoint, publishing: nil)
        XCTAssertEqual(f.runtime.agentSessionLinkPromptContext(for: f.session)?.inventory.linkSetRevision, 3)
        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
        XCTAssertEqual(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch), claim)
        f.runtime.acceptAgentSessionLinkPromptClaim(claim)
        XCTAssertNil(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: .headlessRun(runID: UUID())))
        f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: f.session))
        XCTAssertFalse(f.runtime.agentSessionLinkCanReuseAcceptedPromptClaim(claim, for: f.session, dispatchID: dispatch))
    }

    func testLinkedWakeDraftParksUntilClearUnlessNoticeWithdrawn() async throws {
        enum Scenario: CaseIterable { case empty, text, photo, withdrawn }
        for scenario in Scenario.allCases {
            let f = try linkedWakeDraftFixture()
            let tabID = f.session.tabID
            var starts = [UUID]()
            f.runtime.test_beforeRoutineIdleFollowUpStart = { _, wakeID in
                starts.append(wakeID)
                return false
            }
            switch scenario {
            case .empty: break
            case .text: f.scope.drafts.store(tabID: tabID, text: "Unsent")
            case .photo, .withdrawn: f.session.pendingFileAttachments = [.init(source: .localFile(path: "draft.png"))]
            }
            let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
            f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
            if scenario != .empty {
                let premature = f.session.oversight.pendingAutoWake?.task
                if let premature {
                    addTeardownBlock {
                        premature.cancel()
                        await premature.value
                    }
                }
                try await AsyncTestWait.waitUntil("attempted or deferred: \(scenario)") {
                    !starts.isEmpty || f.session.oversight.autoWakeReevaluationOwed
                }
                XCTAssertTrue(starts.isEmpty, "Wake started over \(scenario) draft")
                XCTAssertTrue(f.session.oversight.autoWakeReevaluationOwed, "\(scenario)")
                XCTAssertNil(f.session.oversight.pendingAutoWake, "A draft must not occupy the wake slot")
                XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
                guard starts.isEmpty else { continue }
                if scenario == .withdrawn {
                    f.runtime.agentSessionLinkPublishPassiveStatusNotices(
                        AgentSessionLinkAutoWakeTests.laneSnapshot(
                            observerEndpoint: f.endpoint, queueRevision: 2, targetIndices: [], laneIndices: [0]
                        ), to: f.endpoint
                    )
                }
                if scenario == .text { f.scope.drafts.store(tabID: tabID, text: "") }
                else { f.session.pendingFileAttachments.removeAll() }
            }
            if scenario == .withdrawn {
                XCTAssertTrue(starts.isEmpty)
                XCTAssertFalse(f.session.oversight.autoWakeReevaluationOwed)
            } else {
                let attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake, "No admission: \(scenario)")
                let task = try XCTUnwrap(attempt.task)
                addTeardownBlock {
                    task.cancel()
                    await task.value
                }
                try await AsyncTestWait.waitUntil("start without another publication: \(scenario)") { !starts.isEmpty }
                await task.value
                XCTAssertEqual(starts, [attempt.wakeID], "\(scenario)")
            }
            XCTAssertNil(f.session.oversight.pendingAutoWake)
            XCTAssertTrue(f.session.items.isEmpty)
        }
    }

    func testLinkedWakeDraftPollCoverageUsesLivePolicyAndExactBaseline() throws {
        let f = try linkedWakeDraftFixture()
        f.session.runState = .running
        let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint, targetIndices: [], laneIndices: [0])
        let lane = try XCTUnwrap(snapshot.autoWakeLanes.first)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        func covered() -> Bool {
            f.runtime.statusWakeLanes(for: f.endpoint, queueEpoch: snapshot.queueEpoch, queueRevision: snapshot.queueRevision)[lane.reference] == lane.targetEndpoint
        }
        XCTAssertTrue(covered(), "The poll's own run is not a blocker and a pending edge is not required")
        XCTAssertTrue(f.runtime.statusWakeLanes(for: f.endpoint, queueEpoch: UUID(), queueRevision: snapshot.queueRevision).isEmpty)
        f.session.oversight.autoWakeOnUpdates = false
        XCTAssertFalse(covered())
        f.session.oversight.autoWakeOnUpdates = true
        let key = AgentSessionLinkAutoWakeSnoozeKey(observerEndpoint: f.endpoint, reference: lane.reference)
        f.session.oversight.autoWakeSnoozes[key] = .init(key: key, deadline: .now.advanced(by: .seconds(60)), origin: .user)
        XCTAssertFalse(covered())
        XCTAssertNotNil(f.session.oversight.autoWakeSnoozes.removeValue(forKey: key))
        f.session.draftText = "unsent"
        XCTAssertFalse(covered())
        f.session.draftText = ""
        XCTAssertTrue(covered())
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertFalse(f.session.oversight.autoWakeReevaluationOwed)
        f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.endpoint.sessionID, workspaceID: f.endpoint.workspaceID))
        XCTAssertFalse(covered())
    }

    func testLinkedWakeDraftIntakeRetainsExactPurposefulOccurrences() async throws {
        let f = try linkedWakeDraftFixture()
        let lane = try XCTUnwrap(AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint).autoWakeLanes.first)
        var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: f.endpoint)
        notices.enable(samples: [.init(
            reference: lane.reference, targetEndpoint: lane.targetEndpoint, targetSessionID: lane.targetSessionID,
            displayName: nil, status: .running
        )], linkSetRevision: 1)
        notices.setAutoWakeLanes([lane])
        XCTAssertTrue(notices.hasRunningBaseline(lane.reference, target: lane.targetEndpoint))
        XCTAssertFalse(notices.hasRunningBaseline(lane.reference, target: f.endpoint))
        XCTAssertEqual(notices.requestAttention(
            reference: lane.reference, targetEndpoint: lane.targetEndpoint, targetSessionID: lane.targetSessionID, linkSetRevision: 1
        ), .accepted)
        // Keep the producer parked after the final intake releases so its exact admission is observable.
        f.session.runState = .running
        f.runtime.test_beforeRoutineIdleFollowUpStart = { _, _ in
            XCTFail("Active observer started a second run")
            return false
        }
        let first = f.session.beginDraftAttachmentIntake()
        let second = f.session.beginDraftAttachmentIntake()
        let snapshot = notices.snapshot
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        XCTAssertTrue(f.session.oversight.autoWakeReevaluationOwed)
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        first.cancel()
        f.session.pendingFileAttachments = [.init(source: .localFile(path: "draft.png"))]
        second.cancel()
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
        f.session.pendingFileAttachments.removeAll()
        try await AsyncTestWait.waitUntil("both intakes released") { !f.session.hasLinkedWakeDraft }
        let attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        await attempt.task?.value
        XCTAssertEqual(attempt.requiredAttentionOccurrence, snapshot.attentionRequests.first?.occurrence)
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
    }

    func testLinkedWakeDraftStopSuppressesOnlyDeferredUpdate() async throws {
        let f = try linkedWakeDraftFixture()
        var starts = [UUID]()
        f.runtime.test_beforeRoutineIdleFollowUpStart = { _, id in
            starts.append(id)
            return false
        }
        let first = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        f.session.draftText = "unsent"
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(first, to: f.endpoint)
        f.runtime.agentSessionLinkRetractAutoWakeForUserStop(f.session)
        f.session.draftText = ""
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertEqual(f.session.oversight.suppressedWakeFingerprint, first.wakeEligibilityFingerprint)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(
            AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint, queueRevision: 2, edgeSequenceOffset: 1), to: f.endpoint
        )
        let fresh = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("new edge after Stop") { !starts.isEmpty }
        await fresh.task?.value
        XCTAssertEqual(starts, [fresh.wakeID])
    }

    func testLinkedWakeDraftRejectedSendRetainsUpdateUntilRestoredDraftClears() async throws {
        let f = try linkedWakeDraftFixture()
        var starts = [UUID]()
        f.runtime.test_beforeRoutineIdleFollowUpStart = { _, id in
            starts.append(id)
            return false
        }
        let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        let scheduled = try XCTUnwrap(f.session.oversight.pendingAutoWake?.task)
        f.scope.drafts.store(tabID: f.session.tabID, text: "unsent")
        XCTAssertTrue(scheduled.isCancelled)
        await scheduled.value
        guard case let .unique(writer) = f.scope.resolveWriter(sessionID: f.endpoint.sessionID),
              case let .success(command) = writer.admitCommand(),
              let target = f.scope.submissions.programmaticTarget(command) else { return XCTFail("Expected exact writer") }
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "unsent")
        guard case let .claimed(claim) = f.scope.submissions.claim(attempt, command: command) else { return XCTFail("Expected claim") }
        XCTAssertTrue(f.scope.submissions.clearSubmittedDraft(claim))
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        f.scope.drafts.restore(tabID: f.session.tabID, text: "unsent", message: "Rejected", strategy: .replaceAlways)
        XCTAssertTrue(f.scope.submissions.release(claim))
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertEqual(f.session.draftText, "unsent")
        XCTAssertTrue(starts.isEmpty)
        f.scope.drafts.store(tabID: f.session.tabID, text: "")
        let retry = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("clear after rejection") { !starts.isEmpty }
        await retry.task?.value
        XCTAssertEqual(starts, [retry.wakeID])
    }

    func testLinkedWakeDraftPasteAtStartYieldsAndManualWakeRemainsAvailable() async throws {
        let f = try linkedWakeDraftFixture()
        let photo = AgentFileAttachment(source: .localFile(path: "draft.png"))
        var starts = [UUID]()
        f.runtime.test_beforeRoutineIdleFollowUpStart = { session, id in
            starts.append(id)
            if session.oversight.pendingAutoWake?.isManual == true { return false }
            session.pendingFileAttachments = [photo]
            return true // The production recheck, not the test hook, must refuse this start.
        }
        let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
        let initial = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("definitive no-call after paste") {
            !starts.isEmpty && f.session.oversight.pendingAutoWake == nil
        }
        await initial.task?.value
        XCTAssertTrue(f.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(f.session.pendingFileAttachments, [photo])
        guard case .scheduled = f.runtime.agentSessionLinkRequestManualWakeNow(for: f.endpoint) else { return XCTFail("Manual wake blocked by draft") }
        let manual = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        try await AsyncTestWait.waitUntil("explicit wake reaches start") { starts.count == 2 }
        await manual.task?.value
        XCTAssertEqual(starts, [initial.wakeID, manual.wakeID])
        XCTAssertEqual(f.session.pendingFileAttachments, [photo])
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
    }

    func testLinkedWakeDraftPhotoAfterPreparationFencesFirstPhysicalDispatch() async throws {
        for paste in [false, true] {
            let f = try linkedWakeDraftFixture()
            let snapshot = AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint)
            f.runtime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: f.endpoint)
            let attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
            // Take over the scheduled producer before it can run; drive the real claim and transport gate synchronously.
            attempt.task?.cancel()
            await attempt.task?.value
            let dispatch = AgentSessionLinkPromptDispatchID.autoWake(wakeID: attempt.wakeID)
            let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
            XCTAssertNotNil(claim.passive)
            _ = try XCTUnwrap(f.runtime.agentSessionLinkPrepareAutoWakeDispatch(wakeID: attempt.wakeID, endpoint: f.endpoint))
            let photo = AgentFileAttachment(source: .localFile(path: "draft.png"))
            if paste { f.session.pendingFileAttachments = [photo] }
            let acquired = f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch)
            XCTAssertEqual(acquired, !paste, "Late photo: \(paste)")
            if paste {
                XCTAssertEqual(f.session.pendingFileAttachments, [photo])
                XCTAssertNil(f.session.oversight.lastOversightWakeDispatch)
                XCTAssertNil(f.session.oversight.suppressedWakeFingerprint)
                XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], snapshot)
                XCTAssertTrue(f.session.items.isEmpty)
            }
            f.runtime.abandonAgentSessionLinkPromptClaim(claim)
            f.session.oversight.pendingAutoWake = nil
        }
    }

    func testWindowFreeRepeatedStopTombstoneFencesPhysicalDispatchAndKeepsUnpaidBatch() throws {
        let f = try fixture()
        f.runtime.agentSessionLinkPublishPromptInventory(
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1), to: f.endpoint
        )
        f.session.oversight.autoWakeOnUpdates = true
        f.session.runState = .running
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(
            AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint), to: f.endpoint
        )
        var attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        attempt.phase = .preparingDispatch
        f.session.oversight.pendingAutoWake = attempt
        for reason: AgentSessionLinkAutoWakeCancellationReason in [.localUserWon, .localUserWon, .endpointInvalidated] {
            f.runtime.cancelAgentSessionLinkAutoWake(for: f.endpoint, reason: reason)
        }
        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertEqual(f.runtime.agentSessionLinkEffectiveDispatchID(for: f.session, dispatchID: dispatch).autoWakeID, attempt.wakeID)
        let decorated = f.runtime.agentSessionLinkDecoratedProviderText("", session: f.session, dispatchID: dispatch)
        let acquired = f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch)
        // Rendering may retain the unpaid claim; only the physical fence determines dispatch.
        XCTAssertFalse(!decorated.mustAbortDispatch && acquired)
        XCTAssertFalse(acquired)
        f.runtime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: f.session, dispatchID: dispatch)
        XCTAssertNil(f.session.oversight.pendingAutoWake)
        XCTAssertFalse(try XCTUnwrap(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]).entries.isEmpty)
        XCTAssertTrue(f.session.items.isEmpty)
    }

    func testLosingCommandOwnerPreservesOrdinaryFallbackButCannotPartiallyConsumeWakeReceipt() throws {
        final class Owner {}
        var owner: Owner? = Owner()
        weak let weakOwner = owner
        let f = try fixture(isAvailable: { [weak owner] in owner != nil })
        f.runtime.agentSessionLinkPublishPromptInventory(
            AgentSessionLinkAutoWakeTests.inventory(observerSessionID: f.endpoint.sessionID, revision: 1), to: f.endpoint
        )
        f.session.runState = .running
        f.session.oversight.autoWakeOnUpdates = true
        f.runtime.agentSessionLinkPublishPassiveStatusNotices(
            AgentSessionLinkAutoWakeTests.laneSnapshot(observerEndpoint: f.endpoint), to: f.endpoint
        )
        var attempt = try XCTUnwrap(f.session.oversight.pendingAutoWake)
        attempt.task?.cancel()
        attempt.phase = .preparingDispatch
        f.session.oversight.pendingAutoWake = attempt
        let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let claim = try XCTUnwrap(f.runtime.agentSessionLinkPromptClaim(for: f.session, dispatchID: dispatch))
        XCTAssertNotNil(claim.passive)
        let before = f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID]
        owner = nil
        XCTAssertNil(weakOwner, "Runtime command closures must not retain the presentation adapter")
        XCTAssertFalse(f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch))
        f.runtime.acceptAgentSessionLinkDispatch(session: f.session, context: nil, claim: claim)
        XCTAssertTrue(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim))
        XCTAssertEqual(f.session.oversight.pendingAutoWake?.wakeID, attempt.wakeID)
        XCTAssertEqual(f.runtime.agentSessionLinkPassiveNoticesBySessionID[f.endpoint.sessionID], before)
        XCTAssertTrue(f.session.items.isEmpty)
        f.session.oversight.pendingAutoWake = nil
        XCTAssertTrue(f.runtime.agentSessionLinkAcquirePhysicalDispatch(for: f.session, dispatchID: dispatch), "Keep the old ordinary-run fallback until independent execution command composition replaces the legacy adapter")
        XCTAssertTrue(f.runtime.agentSessionLinkPromptClaimStore.isPending(claim))
    }

    func testWindowFreeRouteQualificationRejectsRecycledObjectAfterAuthorityHop() async throws {
        let f = try fixture()
        f.session.selectedAgent = .codexExec
        let gate = AutoWakeCatalogAuthorityGate()
        f.runtime.test_agentSessionLinkHasActiveOutboundLink = { _ in await gate.requirement() }
        let waiting = Task { @MainActor in await f.runtime.qualifyProviderInputRoute(for: f.session) }
        await gate.waitUntilEntered()
        let successor = AgentTabSession(tabID: f.session.tabID)
        try successor.installPersistentSessionBinding(XCTUnwrap(f.session.persistentSessionBindingIdentity))
        f.scope.replaceSessions([successor.tabID: successor])
        await gate.open()
        let result = await waiting.value
        XCTAssertEqual(result, .unavailable)
        XCTAssertFalse(result.allowsDispatch)
        XCTAssertNil(f.runtime.agentSessionLinkPromptContext(for: successor))
    }
}
