import AppKit
import Combine
import Foundation
import MCP
import Observation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
import XCTest

#if DEBUG
    @MainActor
    final class NewWindowInitialSelectionTests: XCTestCase {
        typealias Fixture = NewWindowInitialSelectionFixture

        func assertTablessSessionRefusesAmbiguousStashes(
            secondWindowArrivesDuringHydration: Bool, requiresRebind: Bool = false, duplicateWrapper: Bool = false
        ) async throws {
            let original = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            let selected = ComposeTabState(name: "Selected")
            let sessionID = UUID()
            let originalSessionID = requiresRebind ? UUID() : sessionID
            let tab = ComposeTabState(name: "Stashed", activeAgentSessionID: originalSessionID)
            let stash = StashedTab(tab: tab)
            workspace.composeTabs = [selected]
            workspace.activeComposeTabID = selected.id
            let unrelated = StashedTab(id: stash.id, tab: ComposeTabState(name: "Unrelated", activeAgentSessionID: UUID()))
            let stashes = duplicateWrapper ? [unrelated, stash] : [stash]
            workspace.stashedTabs = stashes
            try await Fixture.run(seeds: [original, workspace]) { f in
                let first = f.makeWindow()
                let second = f.makeWindow()
                let registry = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ambiguous-session-link-\(UUID()).json")
                )
                for window in [first, second] {
                    await window.workspaceManager.awaitInitialized()
                    _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    XCTAssertNil(window.agentModeViewModel.sessions[tab.id])
                    window.windowStatesManager = registry
                    if window === first || (!duplicateWrapper && !secondWindowArrivesDuringHydration) { registry.registerWindowState(window) }
                }
                defer {
                    if registry.allWindows.contains(where: { $0 === second }) { registry.unregisterWindowState(second) }
                    registry.unregisterWindowState(first)
                }
                registry.loadWindowRestoreSessionIfNeeded()
                let active = try XCTUnwrap(first.workspaceManager.activeWorkspace)
                let session = AgentSession(id: sessionID, workspaceID: active.id, composeTabID: tab.id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(session, for: active)
                let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(workspace.id)&session_id=\(sessionID)&window_id=\(first.windowID)"))

                for window in [first, second] {
                    await window.workspaceManager.awaitOwnSavesForWindowClose()
                    window.workspaceManager.resetWorkspaceSaveDiagnosticsForTesting()
                }
                let before = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(active.id)
                XCTAssertNotNil(before)
                XCTAssertNil(before?.revisions.dirtyRevision)
                if secondWindowArrivesDuringHydration {
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                        if id == sessionID { await MainActor.run { registry.registerWindowState(second) } }
                    }
                    await router.route(url: url)
                    await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                    XCTAssertTrue(registry.allWindows.contains { $0 === second }, "The competing carrier arrived during hydration")
                } else {
                    await router.route(url: url)
                    XCTAssertNil(first.agentModeViewModel.sessions[tab.id], "Ambiguity must stop hydration")
                }
                XCTAssertNil(second.agentModeViewModel.sessions[tab.id])
                for window in [first, second] {
                    XCTAssertEqual(window.promptManager.activeComposeTabID, selected.id)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.id), stashes.map(\.id))
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.tab.id), stashes.map(\.tab.id))
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.last?.tab.activeAgentSessionID, originalSessionID)
                    XCTAssertFalse(window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.id == tab.id } ?? true)
                    await window.workspaceManager.awaitOwnSavesForWindowClose()
                    XCTAssertEqual(window.workspaceManager.workspaceSaveDiagnosticsForTesting(workspaceID: active.id).attemptCount, 0)
                }
                let snapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(active.id)
                let document = try XCTUnwrap(snapshot?.document)
                let persisted = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: document.documentBytes, fileURL: document.fileURL, preserveUnreadableDocument: false
                )
                XCTAssertEqual(persisted.stashedTabs.map(\.id), stashes.map(\.id))
                XCTAssertEqual(persisted.stashedTabs.map(\.tab.id), stashes.map(\.tab.id))
                XCTAssertEqual(persisted.stashedTabs.last?.tab.activeAgentSessionID, originalSessionID)
                XCTAssertNil(snapshot?.revisions.dirtyRevision)
                XCTAssertEqual(snapshot?.revisions.workingRevision, before?.revisions.workingRevision)
                XCTAssertFalse(persisted.composeTabs.contains { $0.id == tab.id })
            }
        }

        /// Deliver the real release notification while the visit is suspended, then simulate
        /// a cleanup deadline. The writer and the handoff still use the production registry.
        final class LateCleanupVisit: PreparedAgentSessionRuntimeRegistry {
            let manager = WindowStatesManager.shared
            let transcript: AgentRunningSessionTranscript
            var endedPreparation = false
            var sawRelease = false

            init(_ reader: AgentWindowSessionProjection) {
                transcript = reader.transcript
            }

            func hasPreparedRuntime(_ id: UUID) -> Bool {
                manager.sessionLinkHost.hasPreparedRuntime(id)
            }

            func claimPreparedRuntimeVisit(_ id: UUID) -> Bool {
                manager.sessionLinkHost.claimPreparedRuntimeVisit(id)
            }

            func finishPreparedRuntimeVisit(_ id: UUID) {
                manager.sessionLinkHost.finishPreparedRuntimeVisit(id)
            }

            func beginPreparedOversightPreparation(_ id: UUID) {
                manager.sessionLinkHost.beginPreparedOversightPreparation(id)
            }

            func endPreparedOversightPreparation(_ id: UUID) {
                manager.sessionLinkHost.endPreparedOversightPreparation(id)
            }

            func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool) async -> Bool {
                guard !endedPreparation, sessionID == transcript.sessionID, !preparingReplacement else {
                    return await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: sessionID, preparingReplacement: preparingReplacement)
                }
                endedPreparation = true
                XCTAssertNotNil(transcript.snapshot)
                manager.sessionLinkHost.endPreparedOversightPreparation(sessionID)
                _ = await manager.sessionLinkHost.releasePreparedOversightOwnerForVisit(sessionID: sessionID)
                do {
                    try await AsyncTestWait.waitUntil("writer release delivered during handoff") {
                        self.transcript.snapshot == nil && !self.manager.sessionLinkHost.hasPreparedRuntime(sessionID)
                    }
                    sawRelease = true
                } catch {
                    XCTFail("Missing release while the visit was waiting. \(error)")
                }
                return false
            }

            func queuePreparedRuntimeVisit(_ id: UUID, resume: @escaping @MainActor () async -> Void) {
                manager.sessionLinkHost.queuePreparedRuntimeVisit(id, resume: resume)
            }

            func prepareScopedSavedTarget(_ id: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool {
                await manager.sessionLinkHost.prepareScopedSavedTarget(id, isStillAuthorized: isStillAuthorized)
            }
        }

        func verifySharedSessionHandoff(childSelectedOnEntry: Bool, lateCleanup: Bool, switchDuringLoad: Bool = false) async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let sessionID = UUID()
            let lane = ComposeTabState(name: "Child", activeAgentSessionID: sessionID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Child workspace")
            workspace.composeTabs = [foreground, lane]
            workspace.activeComposeTabID = childSelectedOnEntry ? lane.id : foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let first = fixture.makeWindow()
                    let second = fixture.makeWindow()
                    for window in [first, second] {
                        await window.workspaceManager.awaitInitialized()
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    }
                    // Cover both a local tab visit and opening the workspace with the live child
                    // already selected. In the latter case its writer must predate both windows' visits.
                    if !childSelectedOnEntry {
                        let switched = await first.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                        XCTAssertTrue(switched.didSwitch)
                    }
                    let active = try XCTUnwrap(first.workspaceManager.workspace(withID: workspace.id))
                    XCTAssertEqual(active.activeComposeTabID, workspace.activeComposeTabID)
                    XCTAssertNotEqual(second.workspaceManager.activeWorkspaceID, workspace.id)
                    let original = AgentChatItem(kind: .user, text: "Question from a saved agent", sequenceIndex: 0)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: lane.id, name: lane.name,
                        items: [AgentChatItemPersist(from: original)]
                    ), for: active)
                    let manager = WindowStatesManager.shared
                    manager.sessionLinkHost.beginPreparedOversightPreparation(sessionID)
                    var held = true
                    var visit: LateCleanupVisit?
                    defer {
                        first.agentModeViewModel.preparedSessionRuntimes = manager.sessionLinkHost
                        if held, visit?.endedPreparation != true { manager.sessionLinkHost.endPreparedOversightPreparation(sessionID) }
                    }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(sessionID, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: sessionID)
                    let originalRun = UUID()
                    writer.session.installRunID(originalRun)
                    writer.session.runState = .running
                    defer {
                        if writer.session.runID == originalRun {
                            writer.session.clearPendingApprovals()
                            _ = writer.session.clearRunID(ifCurrent: originalRun)
                            writer.session.runState = .completed
                        }
                    }
                    let approval = AgentApprovalRequest(
                        requestID: .acp("shared-approval"), method: "session/request_permission",
                        kind: .commandExecution, threadID: "t", turnID: "turn", itemID: "tool", plainApproveAvailable: true
                    )
                    writer.session.enqueuePendingApproval(approval)
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    let route = AgentSessionDeepLinkRoute(
                        workspaceID: workspace.id, tabID: lane.id, sessionID: sessionID, interactionID: approval.id
                    )
                    if switchDuringLoad {
                        let model = first.agentModeViewModel
                        model.setAgentModeActive(true)
                        let gate = fixture.makeGate()
                        let entered = OSAllocatedUnfairLock(initialState: false)
                        writer.session.displayProjectionTranscriptRevision = nil
                        AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: lane.id) { _ in
                            entered.withLock { $0 = true }
                            await gate.wait()
                        }
                        defer {
                            AgentSessionTranscriptRefreshRuntime.test_setOffMainRefreshComputeGate(for: lane.id, nil)
                            gate.release()
                        }
                        let reveals = model.notificationAttention.revealRequests.sink { tabID in
                            XCTAssertNotEqual(tabID, lane.id, "A superseded route must not reveal the pending approval")
                        }
                        defer { reveals.cancel() }
                        let pending = Task { await first.routeToAgentSession(route, validatedWorkspace: active) }
                        defer { pending.cancel() }
                        try await AsyncTestWait.waitUntil("the selected reader is building its first snapshot") {
                            entered.withLock { $0 } && model.ui.sharedSession.current?.transcript.isLoading == true
                        }
                        fixture.ownAgentHostForCleanup(model.runtimeHost)
                        XCTAssertNil(model.ui.sharedSession.current?.transcript.snapshot)
                        await first.promptManager.switchComposeTab(foreground.id)
                        gate.release()
                        let result = await pending.value
                        XCTAssertEqual(result, .tabUnavailable)
                        XCTAssertEqual(first.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertNil(model.ui.sharedSession.current)
                        XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                        XCTAssertTrue(writer.isCurrent)
                        return
                    }
                    for window in [first, second] {
                        let model = window.agentModeViewModel
                        model.setAgentModeActive(true)
                        let routed = await window.routeToAgentSession(route, validatedWorkspace: active)
                        fixture.ownAgentHostForCleanup(model.runtimeHost)
                        XCTAssertFalse(model.runtimeHost === writer.scope.executableHost, "A child host cannot own the entire window")
                        XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                        XCTAssertTrue(writer.isCurrent)
                        XCTAssertEqual(routed, .routed)
                        XCTAssertTrue(model.isAgentSessionDisplayed(tabID: lane.id, sessionID: sessionID))
                        XCTAssertNil(model.sessions[lane.id])
                    }
                    let activeReader = try XCTUnwrap(first.agentModeViewModel.ui.sharedSession.current)
                    let hidden = second.agentModeViewModel
                    let oldReader = try XCTUnwrap(hidden.ui.sharedSession.current)
                    activeReader.draft.text = "first reader"
                    oldReader.draft.text = "second reader"
                    hidden.setAgentModeActive(false)
                    oldReader.submitApprovalDecision(requestID: approval.id, decision: .decline)
                    XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                    let inactiveSend = await oldReader.send("second reader")
                    guard case .blocked = inactiveSend else { return XCTFail("A hidden reader must not send") }
                    if lateCleanup {
                        visit = LateCleanupVisit(activeReader)
                        first.agentModeViewModel.preparedSessionRuntimes = visit
                    }
                    activeReader.submitApprovalDecision(requestID: approval.id, decision: .accept)
                    XCTAssertNil(writer.session.pendingApproval)
                    _ = writer.session.clearRunID(ifCurrent: originalRun)
                    writer.session.runState = .completed
                    writer.scope.presentation.runStateChanged(writer.session)
                    if !lateCleanup {
                        manager.sessionLinkHost.endPreparedOversightPreparation(sessionID)
                        held = false
                    }
                    try await AsyncTestWait.waitUntil("visible reader takes over after release", timeout: 15) {
                        first.agentModeViewModel.sessions[lane.id]?.hasLoadedPersistedState == true
                            && first.agentModeViewModel.draftRuntime.text(for: lane.id) == "first reader"
                    }
                    if lateCleanup { XCTAssertEqual(visit?.sawRelease, true) }
                    XCTAssertNil(hidden.sessions[lane.id])
                    hidden.setAgentModeActive(true)
                    let successor = try XCTUnwrap(hidden.ui.sharedSession.current)
                    XCTAssertFalse(successor === oldReader)
                    XCTAssertTrue(successor.isCurrent())
                    XCTAssertFalse(oldReader.isCurrent())
                    XCTAssertFalse(successor.isRetainedSession)
                    XCTAssertEqual(successor.draft.text, "second reader")
                    XCTAssertEqual(first.agentModeViewModel.draftRuntime.text(for: lane.id), "first reader")
                    XCTAssertNil(hidden.sessions[lane.id])
                }
            }
        }

        func childAdmission(
            host: AgentSessionRuntimeHost, source: AgentTabSession, tab: ComposeTabState, workspaceID: UUID, runID: UUID
        ) async throws -> AgentRunHostAdmission {
            let command = try host.scope.admit(session: source, expectedWorkspaceID: workspaceID)
            let connectionID = UUID()
            var context = MCPTabContextSnapshot(
                tabID: tab.id, windowID: host.routeID, workspaceID: workspaceID, promptText: "", selection: tab.selection,
                selectedMetaPromptIDs: [], tabName: tab.name, runID: runID, activeAgentSessionID: command.identity.sessionID, explicitlyBound: false
            )
            context.routeOwnerIdentity = ObjectIdentifier(host.route)
            context.modelWriterAtBinding = .captured(command.identity)
            host.route.runRouteBindings.tabContextByConnectionID[connectionID] = context
            host.route.publishBinding(connectionID: connectionID, context: context)
            await host.route.settleRoutingPublications()
            await ServerNetworkManager.shared.debugSeedConnectionRunRouting(
                connectionID: connectionID, runID: runID, purpose: .agentModeRun, windowID: host.routeID
            )
            addTeardownBlock { @MainActor in
                await ServerNetworkManager.shared.cleanupRunRoutingState(for: runID, windowID: host.routeID)
            }
            let metadata = MCPRequestMetadata(connectionID: connectionID, clientName: nil, windowID: host.routeID)
            return try await AgentRunHostAdmission(host: host, invocation: .trustedLocal(toolName: "agent_run", metadata: metadata))
        }

        func prepareRestoreClassificationRace(
            _ f: Fixture,
            manager: WorkspaceManagerViewModel,
            initiallyPending: Bool
        ) async throws -> (DomainWorkspaceCatalogSnapshot, WorkspaceModel) {
            let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12052)
            let base = await client.snapshot()
            manager.workspaces = try f.decoded(base)
            manager.activeWorkspace = manager.workspace(withID: Fixture.defaultID)
            var target: WorkspaceModel?
            for id in [Fixture.aardvarkID, Fixture.requestedID] {
                let record = try XCTUnwrap(base.workspaces.first { $0.document.workspaceID == id })
                var working = try XCTUnwrap(f.decoded(base).first { $0.id == id })
                working.currentPromptText = "Dirty race working phase"
                let outcome = try await client.replaceWorking(
                    working, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                var saved = working
                saved.consolidatedIntoWorkspaceID = id == Fixture.aardvarkID && initiallyPending ? Fixture.requestedID : nil
                try f.writeDocument(saved)
                if id == Fixture.aardvarkID { target = working }
            }
            let dirty = await client.snapshot()
            XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                dirty, projection: .full(f.decoded(dirty)), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
            ).receipt)
            await manager.awaitAuthorityIncompleteRestoreClassificationForTesting()
            XCTAssertEqual(manager.pendingConsolidatedRestoreIDs.contains(Fixture.aardvarkID), initiallyPending)
            manager.activeWorkspace = manager.workspace(withID: Fixture.aardvarkID)
            return try (dirty, XCTUnwrap(target))
        }

        func assertCanonicalOversightLabelsThroughCoveredReconciliations(
            window: WindowState, endpoint: DomainAgentSessionLinkEndpointIdentity,
            authority: DomainWorkspaceAuthorityClient, fixture: Fixture
        ) async throws {
            let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let workspaceManager = window.workspaceManager
            let manager = WindowStatesManager.shared
            for coveringPreparation in [1, 2] {
                await window.joinDomainWorkspaceBridgeForTesting()
                let previous = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                let snapshot = await authority.canonicalWorkspaceSnapshot(endpoint.workspaceID)
                let record = try XCTUnwrap(snapshot)
                let workspaceName = "Covered workspace \(coveringPreparation)"
                let laneName = "Covered lane \(coveringPreparation)"
                var changed = try JSONDecoder().decode(WorkspaceModel.self, from: record.document.documentBytes)
                changed.name = workspaceName
                let tabIndex = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == endpoint.tabID })
                changed.composeTabs[tabIndex].name = laneName
                let saved = try await authority.save(
                    changed, fileURL: record.document.fileURL, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(saved.disposition, .applied)

                let catalog = await fixture.runtime.workspaceStore.snapshot()
                let gate = fixture.makeGate()
                let entered = Signal("preparation held before covering oversight metadata")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations < coveringPreparation {
                        XCTAssertTrue(workspaceManager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: workspaceManager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    entered.fire()
                    await gate.wait()
                }
                defer {
                    bridge.catalogPreparationDidFinishForTesting = nil
                    gate.release()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await fixture.wait(entered)
                let covering = try XCTUnwrap(try workspaceManager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(fixture.decoded(catalog)), preferredActiveWorkspaceID: workspaceManager.activeWorkspaceID,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertEqual(covering.kind, .full)
                let stillRetained = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(stillRetained.displayName, previous.displayName)
                XCTAssertEqual(stillRetained.locationLabel, previous.locationLabel)
                gate.release()

                let accepted = try await fixture.awaitCatalogProjection(window)
                XCTAssertEqual(preparations, coveringPreparation)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .metadata)
                let reloaded = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                XCTAssertEqual(reloaded.displayName, laneName)
                XCTAssertEqual(reloaded.locationLabel, "\(workspaceName) (main)")
            }
        }

        func assertNewLaneUpdate(target: AgentSessionLinkEndpointCandidate, label: String) throws {
            let observer = DomainAgentSessionLinkEndpointIdentity(
                windowID: target.windowID, workspaceID: target.workspaceID, tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
            let observation = WindowStatesManager.shared.sessionLinkHost.agentSessionLinkObservationSnapshot(for: target)
            let inventory = AgentSessionLinkPromptInventory(observerSessionID: observer.sessionID, linkSetRevision: 1, items: [
                .init(targetSessionID: target.sessionID, displayName: observation.displayName, capabilityNames: ["poll", "read", "wait"])
            ])
            let pending = AgentSessionLinkPassiveStatusNotices.Snapshot(
                observerEndpoint: observer, queueEpoch: UUID(), queueRevision: 1, linkSetRevision: 1,
                isEnabled: true, isDeliverable: true, entries: [.init(
                    reference: ref, targetEndpoint: target.domainEndpoint, targetSessionID: target.sessionID,
                    displayName: observation.displayName, fromStatus: .running, toStatus: .idle, changeSequence: 1
                )], unacknowledgedOverflowCount: 0, overflowProduced: 0
            )
            let wakeID = UUID()
            let claim = try XCTUnwrap(AgentSessionLinkOutboundPromptClaimStore().claim(
                dispatchID: .autoWake(wakeID: wakeID), epoch: .init(endpoint: observer, allowsSupplement: true),
                inventory: inventory, passiveNotices: pending,
                locationLabelsByReference: target.locationLabel.map { [ref: $0] } ?? [:], render: AgentSessionLinkPrompts.rendered
            ))
            let row = AgentChatItem.laneUpdateAutoWake(
                wakeID: wakeID, acceptedAt: .now, sequenceIndex: 0, displayAttribution: claim.passive?.displayAttribution
            )
            XCTAssertEqual(row.laneUpdateDisplayAttribution?.labels, [label])
            XCTAssertFalse(claim.fragment.contains("Review checkout"))
        }

        func testJoinedWorkspaceOpenRechecksTheExactDestinationAfterFolderValidation() async throws {
            typealias Result = WindowRoutingService.AgentWorkspaceOpenResult
            for result in [Result.opened(17), .alreadyOpen(17)] {
                let changed = try await result.confirmingDestination(
                    joining: true, destinationIsCurrent: { _ in false }, canDispatch: { true }, readyWindowID: { $0 }
                )
                XCTAssertEqual(changed, .unconfirmed(17))
                for remaining in [nil, 18, 17] as [Int?] {
                    var ready: Int? = 17
                    let confirmed = try await result.confirmingDestination(joining: true, destinationIsCurrent: { _ in
                        // The original window closes or switches while the folder check is outstanding.
                        await Task.yield()
                        ready = remaining
                        return true
                    }, canDispatch: { true }, readyWindowID: { requested in
                        XCTAssertEqual(requested, 17)
                        return ready
                    })
                    XCTAssertEqual(confirmed, remaining == 17 ? .alreadyOpen(17) : .unconfirmed(17))
                }
            }
        }

        func testCorrelatedOpenChecksAdmissionBeforeCallingTheOpener() async throws {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("open-admission-\(UUID()).json"),
                openMainWindow: { _ in XCTFail("A revoked request must never dispatch a SwiftUI open") },
                discardPendingIntent: { _ in }
            )
            do {
                _ = try await manager.openNewMainWindow(admitDispatch: { false })
                XCTFail("Expected cancellation at the dispatch boundary")
            } catch is CancellationError {}
        }

        func testAgentFolderCreatesOneSavedWorkspaceAndReusesItThroughSymlink() async throws {
            try await Fixture.run { f in
                let root = f.base.appendingPathComponent("project", isDirectory: true)
                let alias = f.base.appendingPathComponent("alias")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let path = try XCTUnwrap(DomainWorkspaceAuthorityClient.canonicalAgentFolder(alias.path))
                XCTAssertEqual(path, DomainWorkspaceAuthorityClient.canonicalAgentFolder(root.path))
                let denied = try await client.resolveAgentFolder(path, fileURL: f.workspaceURL(for:), canDispatch: { false })
                XCTAssertEqual(denied, .ineligible)
                let before = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(before.entries.count, Fixture.standardSeeds.count)
                let first = try await client.resolveAgentFolder(path, fileURL: {
                    WorkspaceManagerViewModel.documentURL(for: $0, baseRoot: f.runtime.configuration.workspaceStorageDirectory)
                }, canDispatch: { true })
                guard case let .resolved(id) = first else { return XCTFail("Expected a new saved workspace") }
                let record = await client.canonicalWorkspaceSnapshot(id)
                XCTAssertEqual(record?.document.metadata.isSavedWorkspace, true)
                XCTAssertEqual(record?.document.metadata.repoPaths, [path])
                let manager = f.makeManager()
                let destination = await manager.savedAgentOpenDestination(id: id, client: client)
                XCTAssertEqual(destination?.id, id)
                let detached = await WorkspaceManagerViewModel.savedAgentOpenDestination(id: id, client: client, presenter: nil)
                XCTAssertEqual(detached?.agentOpenDestination, destination?.agentOpenDestination)
                let saved = try XCTUnwrap(detached)
                XCTAssertEqual(record?.document.fileURL, f.workspaceURL(for: saved))
                XCTAssertNotEqual(manager.activeWorkspaceID, id)
                let second = try await client.resolveAgentFolder(alias.path, fileURL: f.workspaceURL(for:), canDispatch: { true })
                XCTAssertEqual(second, .resolved(id))
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, before.entries.count + 1)
            }
        }

        func testAgentFolderApprovalCannotBeReusedForANewMultiRootMatch() async throws {
            try await Fixture.run { f in
                let root = f.base.appendingPathComponent("chosen", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let approved = try await client.planAgentFolder(root.path).get()
                XCTAssertEqual(approved.destination?.repoPaths, [approved.folder.path])
                let competing = WorkspaceModel(name: "Other", repoPaths: [root.path, "/Applications"], isSavedWorkspace: true)
                let saved = try await client.create(competing, fileURL: f.workspaceURL(for: competing))
                XCTAssertEqual(saved.disposition, .applied)
                let result = try await client.resolveAgentFolder(
                    root.path, approved: approved, fileURL: f.workspaceURL(for:), canDispatch: { true }
                )
                XCTAssertEqual(result, .unavailable)
                let current = try await client.planAgentFolder(root.path).get()
                XCTAssertEqual(current.destination, competing.agentOpenDestination)
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, Fixture.standardSeeds.count + 1)
            }
        }

        func testAgentFolderChecksRouteAtCreationAndRejectsRetargetedSymlink() async throws {
            #if DEBUG
                @MainActor final class Gate {
                    var eligible = true
                }
                try await Fixture.run { f in
                    let gate = Gate()
                    let root = f.base.appendingPathComponent("origin", isDirectory: true)
                    let other = f.base.appendingPathComponent("elsewhere", isDirectory: true)
                    let alias = f.base.appendingPathComponent("link")
                    for url in [root, other] {
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    }
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                    var client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                    let approved = try await client.planAgentFolder(alias.path).get()
                    client.commandWillExecuteForTesting = { _ in await MainActor.run { gate.eligible = false } }
                    let result = try await client.resolveAgentFolder(
                        alias.path, approved: approved, fileURL: f.workspaceURL(for:), canDispatch: { gate.eligible }
                    )
                    XCTAssertFalse(gate.eligible)
                    XCTAssertEqual(result, .ineligible)
                    client.commandWillExecuteForTesting = nil
                    try FileManager.default.removeItem(at: alias)
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
                    let changed = try await client.resolveAgentFolder(
                        alias.path, approved: approved, fileURL: f.workspaceURL(for:), canDispatch: { true }
                    )
                    XCTAssertEqual(changed, .unavailable)
                    let after = await client.store.catalogSummarySnapshot()
                    XCTAssertEqual(after.entries.count, Fixture.standardSeeds.count)
                }
            #endif
        }

        func testAgentOpenRejectsRetargetedRootWhilePublishingWindow() async throws {
            try await Fixture.run(beforeRuntimeStart: { f in
                let root = f.base.appendingPathComponent("chosen", isDirectory: true)
                let alias = f.base.appendingPathComponent("shortcut")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                var saved = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.requestedID })
                saved.repoPaths = [alias.path]
                saved.isSavedWorkspace = true
                try f.writeDocument(saved)
            }) { f in
                let manager = f.makeManager()
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let plan = try await client.planAgentFolder(f.base.appendingPathComponent("chosen").path).get()
                let lookup = await manager.savedAgentOpenDestination(id: Fixture.requestedID, client: client)
                let saved = try XCTUnwrap(lookup)
                XCTAssertEqual(plan.destination, saved.agentOpenDestination)
                let alias = f.base.appendingPathComponent("shortcut")
                let other = f.base.appendingPathComponent("replacement", isDirectory: true)
                try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                var changed = false
                manager.agentOpenPublicationBoundaryForTesting = { _, entering in
                    guard entering, !changed else { return }
                    do {
                        try FileManager.default.removeItem(at: alias)
                        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
                        changed = true
                    } catch { XCTFail(String(describing: error)) }
                }
                defer { manager.agentOpenPublicationBoundaryForTesting = nil }
                let accepted = await manager.agentOpenDestinationIsEligible(saved, agentFolder: plan.folder) {
                    XCTFail("A retargeted folder reached publication")
                    return true
                }
                XCTAssertTrue(changed)
                XCTAssertFalse(accepted)
            }
        }

        func testAgentFolderCreationRefusesANewMatchBehindTheApprovalGate() async throws {
            try await Fixture.run { f in
                let root = f.base.appendingPathComponent("new-match", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let other = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let previous = await other.canonicalWorkspaceSnapshot(Fixture.requestedID)
                let record = try XCTUnwrap(previous)
                var saved = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.requestedID })
                saved.repoPaths = [root.path]
                saved.isSavedWorkspace = true
                let updated = saved
                let url = f.workspaceURL(for: updated)
                var client = other
                client.commandWillExecuteForTesting = { _ in
                    do {
                        let result = try await other.replaceWorking(
                            updated, fileURL: url, expectedWorkspaceRevision: record.revisions.workingRevision
                        )
                        XCTAssertEqual(result.disposition, .applied)
                    } catch { XCTFail(String(describing: error)) }
                }
                let result = try await client.resolveAgentFolder(root.path, fileURL: f.workspaceURL(for:), canDispatch: { true })
                XCTAssertEqual(result, .unavailable)
                let final = try await client.planAgentFolder(root.path).get()
                XCTAssertEqual(final.destination?.id, updated.id)
                let catalog = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(catalog.entries.count, Fixture.standardSeeds.count)
            }
        }

        func testAgentFolderMatchesAnyExactRootAndRefusesTies() async throws {
            for ambiguous in [false, true] {
                var seeds = Fixture.standardSeeds
                seeds[1].repoPaths = ["/Users", "/Applications"]
                seeds[2].repoPaths = ["/Users"]
                seeds[2].isSavedWorkspace = ambiguous
                try await Fixture.run(seeds: seeds) { f in
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                    let result = try await client.resolveAgentFolder("/Users", fileURL: f.workspaceURL(for:), canDispatch: { true })
                    if ambiguous {
                        guard case let .ambiguous(candidates) = result else { return XCTFail("Expected a choice of workspaces") }
                        XCTAssertEqual(Set(candidates.map(\.workspaceID)), Set(seeds.dropFirst().map(\.id)))
                        XCTAssertEqual(Set(candidates.map(\.name)), Set(seeds.dropFirst().map(\.name)))
                    } else {
                        XCTAssertEqual(result, .resolved(seeds[1].id))
                    }
                    let after = await client.store.catalogSummarySnapshot()
                    XCTAssertEqual(after.entries.count, seeds.count)
                }
            }
        }

        func testAgentFolderRejectsMissingPathsAndFilesWithoutCreating() async throws {
            try await Fixture.run { f in
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let file = f.base.appendingPathComponent("regular-file")
                try Data().write(to: file)
                for path in [file.path, f.base.appendingPathComponent("missing").path] {
                    let result = try await client.resolveAgentFolder(path, fileURL: f.workspaceURL(for:), canDispatch: { true })
                    XCTAssertEqual(result, .unavailable)
                }
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, Fixture.standardSeeds.count)
            }
        }

        func testAgentOpenAcceptsLegacySavedWorkspaceAtLookupAndPublication() async throws {
            var destination = Fixture.model(id: Fixture.requestedID, name: "Legacy saved project")
            // Use an existing macOS directory outside the test runner's temporary tree.
            destination.repoPaths = ["/Users"]
            destination.isEphemeral = false
            destination.isSavedWorkspace = nil

            XCTAssertTrue(WorkspaceManagerViewModel.qualifiesAsAgentOpenDestination(destination))
            try await Fixture.run(seeds: [Fixture.standardSeeds[0], destination]) { f in
                let manager = f.makeManager()
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let snapshot = await client.canonicalWorkspaceSnapshot(destination.id)
                let metadata = try XCTUnwrap(snapshot?.document.metadata)
                XCTAssertNil(metadata.isSavedWorkspace)
                XCTAssertEqual(metadata.repoPaths, destination.repoPaths)

                // Pass the model gate even if it regresses, so this also tests the canonical gate independently.
                var candidate = destination
                candidate.isSavedWorkspace = true
                var didPublish = false
                let eligible = await manager.agentOpenDestinationIsEligible(candidate) {
                    didPublish = true
                    return true
                }
                XCTAssertTrue(eligible)
                XCTAssertTrue(didPublish)
            }
        }

        func testAgentOpenRejectsAChangedNameOrRootListAtPublication() async throws {
            var current = Fixture.model(id: Fixture.requestedID, name: "Current")
            current.repoPaths = ["/Users"]
            current.isEphemeral = false
            current.isSavedWorkspace = true
            try await Fixture.run(seeds: [Fixture.standardSeeds[0], current]) { f in
                let manager = f.makeManager()
                var renamed = current
                renamed.name = "Shown for approval"
                var relocated = current
                relocated.repoPaths = ["/Library"]
                for displayed in [renamed, relocated] {
                    XCTAssertNotEqual(displayed.agentOpenDestination, current.agentOpenDestination)
                    let accepted = await manager.agentOpenDestinationIsEligible(displayed) {
                        XCTFail("A different saved destination reached publication")
                        return true
                    }
                    XCTAssertFalse(accepted)
                }
                let accepted = await manager.agentOpenDestinationIsEligible(current)
                XCTAssertTrue(accepted)
            }
        }

        func testAgentOpenRejectsTemporaryAndExcludedDestinations() {
            let exclusions: [(String, (inout WorkspaceModel) -> Void)] = [
                ("ephemeral", { $0.isEphemeral = true }),
                ("explicitly unsaved", { $0.isSavedWorkspace = false }),
                ("legacy temporary root", { $0.repoPaths = ["/tmp/project"] }),
                ("legacy RepoPrompt worktree", { $0.repoPaths = ["/Users/test/.repoprompt-worktrees/project"] }),
                ("legacy Codex worktree", { $0.repoPaths = ["/Users/test/.codex/worktrees/project"] }),
                ("system", { $0.isSystemWorkspace = true }),
                ("hidden", { $0.isHiddenInMenus = true }),
                ("consolidated", { $0.consolidatedIntoWorkspaceID = Fixture.defaultID })
            ]
            for (label, exclude) in exclusions {
                var workspace = Fixture.model(id: Fixture.requestedID, name: "Legacy saved project")
                workspace.repoPaths = ["/Users/test/project"]
                exclude(&workspace)
                XCTAssertFalse(WorkspaceManagerViewModel.qualifiesAsAgentOpenDestination(workspace), label)
            }
        }

        func testAgentOpenRefusesWorkspaceHiddenAfterReloadBeforePublication() async throws {
            let seeds = Fixture.standardSeeds.map { workspace in
                var saved = workspace
                if saved.id == Fixture.requestedID { saved.isSavedWorkspace = true }
                return saved
            }
            try await Fixture.run(seeds: seeds) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let destination = try XCTUnwrap(manager.workspaces.first { $0.id == Fixture.requestedID })
                let eligible = await manager.agentOpenDestinationIsEligible(destination)
                XCTAssertTrue(eligible)

                let entered = Signal("agent open reached active workspace publication")
                let gate = f.makeGate()
                manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
                    guard id == destination.id else { return }
                    entered.fire()
                    await gate.wait()
                }
                defer {
                    manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                    gate.release()
                }
                let recorder = f.makeRecorder(manager: manager)
                let opening = f.startOwned {
                    await manager.requestWorkspaceSwitch(to: destination, silent: true, requiresEligibleAgentDestination: true)
                }
                try await f.wait(entered)
                let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                let snapshot = await client.canonicalWorkspaceSnapshot(destination.id)
                let record = try XCTUnwrap(snapshot)
                var hidden = destination
                hidden.isHiddenInMenus = true
                let document = try DomainWorkspaceAuthorityClient.document(for: hidden, fileURL: record.document.fileURL)
                let result = try await client.saveFailClosed(
                    document, expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                XCTAssertEqual(result.saved?.disposition, .applied)
                gate.release()
                let switchResult = await opening.value
                XCTAssertEqual(switchResult, .blocked("Saved workspace is unavailable."))
                XCTAssertNotEqual(manager.activeWorkspaceID, destination.id)
                XCTAssertFalse(recorder.emittedIDs.contains(destination.id))

                manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                let ordinarySwitch = await manager.requestWorkspaceSwitch(to: destination, silent: true)
                XCTAssertTrue(ordinarySwitch.didSwitch, "Ordinary switches still allow an explicitly selected hidden workspace")
                XCTAssertEqual(manager.activeWorkspaceID, destination.id)
            }
        }

        func testAgentOpenRefusesRootRemovedWhilePublicationGateIsHeld() async throws {
            var destination = Fixture.model(id: Fixture.requestedID, name: "Saved project")
            destination.isSavedWorkspace = true
            try await Fixture.run(seeds: [Fixture.standardSeeds[0], destination], beforeRuntimeStart: { f in
                let root = f.base.appendingPathComponent("repo", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                var rooted = destination
                rooted.repoPaths = [root.path]
                try f.writeDocument(rooted)
            }) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let requested = try XCTUnwrap(manager.workspace(withID: destination.id))
                let root = try XCTUnwrap(requested.repoPaths.first)
                let ready = Signal("agent open reached catalog gate")
                let held = Signal("catalog gate occupied")
                let enter = f.makeGate()
                let release = f.makeGate()
                var attempts = 0
                manager.agentOpenPublicationBoundaryForTesting = { id, entering in
                    guard id == requested.id, entering else { return }
                    attempts += 1
                    guard attempts == 2 else { return }
                    ready.fire()
                    await enter.wait()
                }
                defer {
                    manager.agentOpenPublicationBoundaryForTesting = nil
                    enter.release()
                    release.release()
                }
                var listenerCalls = 0
                let token = manager.addWorkspaceDidSwitchListener(label: "Agent open removed root test") { workspace in
                    if workspace?.id == requested.id { listenerCalls += 1 }
                }
                defer { manager.removeWorkspaceDidSwitchListener(token) }
                let opening = f.startOwned {
                    await manager.requestWorkspaceSwitch(to: requested, silent: true, requiresEligibleAgentDestination: true)
                }
                try await f.wait(ready)
                let store = try XCTUnwrap(f.runtime).workspaceStore
                let holder = f.startOwned {
                    await store.withCanonicalWorkspacePublication(requested.id) { _, _ in
                        await held.fire()
                        await release.wait()
                    }
                }
                try await f.wait(held)
                let queued = Signal("agent open queued behind catalog gate")
                let queuedExpectation = queued.expectation
                await store.testSetCanonicalPublicationQueued { queuedExpectation.fulfill() }
                enter.release()
                try await f.wait(queued)
                await store.testSetCanonicalPublicationQueued(nil)
                try FileManager.default.removeItem(atPath: root)
                release.release()
                await holder.value
                let result = await opening.value
                XCTAssertEqual(result, .blocked("Saved workspace is unavailable."))
                XCTAssertEqual(listenerCalls, 0)
                XCTAssertNotEqual(manager.activeWorkspaceID, requested.id)
            }
        }

        func testAgentOpenOrdersListenerPublicationAgainstHide() async throws {
            for hideBeforePublication in [true, false] {
                var destination = Fixture.model(id: Fixture.requestedID, name: "Saved project")
                destination.isSavedWorkspace = true
                try await Fixture.run(seeds: [Fixture.standardSeeds[0], destination]) { f in
                    let window = f.makeWindow()
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    try await f.awaitCaughtUpWithCatalogBaseline(window)
                    let requested = try XCTUnwrap(manager.workspace(withID: destination.id))
                    let reached = Signal("agent open reached listener publication boundary")
                    let gate = f.makeGate()
                    var publicationAttempts = 0
                    manager.agentOpenPublicationBoundaryForTesting = { id, entering in
                        guard id == requested.id else { return }
                        if entering { publicationAttempts += 1 }
                        guard publicationAttempts == 2, entering == hideBeforePublication else { return }
                        reached.fire()
                        await gate.wait()
                    }
                    var listenerCalls = 0
                    let token = manager.addWorkspaceDidSwitchListener(label: "Agent open ordering test") { workspace in
                        if workspace?.id == requested.id {
                            XCTAssertTrue(DomainWorkspacePublicationFence.isHeldForTesting)
                            listenerCalls += 1
                        }
                    }
                    defer {
                        manager.removeWorkspaceDidSwitchListener(token)
                        manager.agentOpenPublicationBoundaryForTesting = nil
                        gate.release()
                    }
                    let opening = f.startOwned {
                        await manager.requestWorkspaceSwitch(to: requested, silent: true, requiresEligibleAgentDestination: true)
                    }
                    try await f.wait(reached)
                    XCTAssertEqual(listenerCalls, hideBeforePublication ? 0 : 1)
                    let client = DomainWorkspaceAuthorityClient(store: f.runtime.workspaceStore, windowID: -12062)
                    let snapshot = await client.canonicalWorkspaceSnapshot(requested.id)
                    let record = try XCTUnwrap(snapshot)
                    var hidden = requested
                    hidden.isHiddenInMenus = true
                    let document = try DomainWorkspaceAuthorityClient.document(for: hidden, fileURL: record.document.fileURL)
                    let saved = try await client.saveFailClosed(
                        document, expectedWorkspaceRevision: record.revisions.workingRevision,
                        expectedContentDigest: record.document.contentDigest
                    )
                    XCTAssertEqual(saved.saved?.disposition, .applied)
                    gate.release()
                    let result = await opening.value
                    XCTAssertEqual(result, hideBeforePublication ? .blocked("Saved workspace is unavailable.") : .switched)
                    XCTAssertEqual(listenerCalls, hideBeforePublication ? 0 : 1)
                }
            }
        }

        // MARK: Workspace links

        func testWorkspaceLinkWaitsForRestoringWindowBeforeOpeningAnother() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let workspaceManager = window.workspaceManager
                await window.joinDomainWorkspaceBridgeForTesting()

                let windowStates = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent("workspace-link-\(UUID()).json")
                )
                window.windowStatesManager = windowStates
                windowStates.registerWindowState(window)
                defer { windowStates.unregisterWindowState(window) }

                let targetID = Fixture.requestedID
                window.applyWindowRestoreEntry(f.restoreEntry(for: targetID, window: window))
                let routeWaiting = Signal("workspace link waiting for restore")
                let routeFinished = Signal("workspace link finished")
                var opened = 0
                var focused: [Int] = []
                let route = Task {
                    defer { routeFinished.fire() }
                    await AppDeepLinkRouter.routeWorkspaceTarget(resolve: { targetID }, matchingWindow: {
                        workspaceManager.activeWorkspaceID == targetID && !window.hasUnfinishedRestoreExecution
                            ? window.windowID : nil
                    }, waitForRestore: {
                        routeWaiting.fire()
                        return await windowStates.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: targetID)
                    }, open: { _ in
                        opened += 1
                        return nil
                    }, show: { focused.append($0) })
                }
                defer { route.cancel() }
                try await f.wait(routeWaiting)
                XCTAssertEqual(opened, 0)
                XCTAssertTrue(focused.isEmpty)
                await workspaceManager.awaitInitialized()
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.awaitCatalogProjection(window)
                try await f.wait(routeFinished)
                await route.value
                XCTAssertEqual(workspaceManager.activeWorkspaceID, targetID)
                XCTAssertEqual(opened, 0)
                XCTAssertEqual(focused, [window.windowID])
            }
        }

        func testWorkspaceLinkSilentSwitchRestoresTabsAndIgnoresMissingSession() async throws {
            final class ActiveWork: WorkspaceSwitchSessionProvider {
                var count = 1
                var cancellations = 0
                func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
                    [WorkspaceSwitchSessionItem(id: "test", count: count, singularLabel: "test session", pluralLabel: "test sessions")]
                }

                func cancelSwitchSessions() async {
                    cancellations += 1
                }
            }
            let defaultWorkspace = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            let tabs = [ComposeTabState(name: "Saved first"), ComposeTabState(name: "Saved second")]
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs[0].id
            try await Fixture.run(seeds: [defaultWorkspace, workspace]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let work = ActiveWork()
                manager.registerSwitchSessionProvider(work)
                let blocked = await manager.requestWorkspaceSwitch(
                    to: workspace, reason: "workspaceDeepLink", silent: true
                )
                XCTAssertFalse(blocked.didSwitch)
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertFalse(manager.hasPendingSwitchConfirmation)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertEqual(work.cancellations, 0)

                work.count = 0
                let reopened = await manager.requestWorkspaceSwitch(
                    to: workspace, reason: "workspaceDeepLink", silent: true
                )
                XCTAssertTrue(reopened.didSwitch)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)
                let stale = await window.navigateAgentDeepLinkTab(
                    tabs[1].id, sessionID: UUID(), workspaceID: workspace.id, workspaceLink: true
                )
                XCTAssertEqual(stale, .sessionUnavailable)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)
            }
        }

        func testTablessSessionRoutesWaitForInitialCatalogEvenWithoutARestoreSlot() async throws {
            for endpoint in ["agent/session", "workspace/open"] {
                try await Fixture.run(deferredStart: true) { f in
                    let cold = await f.holdColdBootstrap()
                    let window = f.makeWindow()
                    guard await XCTWaiter.fulfillment(of: [cold.entered], timeout: 15) == .completed else {
                        throw Fixture.Failure.timedOut("cold bootstrap entry")
                    }
                    let registry = WindowStatesManager.makeForTesting(
                        windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("cold-link-\(UUID()).json")
                    )
                    window.windowStatesManager = registry
                    registry.registerWindowState(window)
                    defer { registry.unregisterWindowState(window) }
                    registry.loadWindowRestoreSessionIfNeeded()
                    let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                    let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let url = try XCTUnwrap(URL(string: "repoprompt-ce://\(endpoint)?workspace_id=\(Fixture.requestedID)&session_id=\(UUID())"))
                    f.startRuntime()
                    await window.workspaceManager.awaitInitialized()
                    let route = f.startOwned { await router.route(url: url) }
                    try await AsyncTestWait.waitUntil("the session lookup joins cold catalog bootstrap") {
                        bridge.initialProjectionWaiterCountForTesting == 1
                    }
                    await cold.gate.release()
                    try await f.joinRuntimeStartAndValidateSeeds()
                    await route.value
                    XCTAssertNotNil(window.workspaceManager.workspace(withID: Fixture.requestedID))
                    XCTAssertEqual(registry.allWindows.count, 1, "An unknown session cannot open a new window")
                }
            }
        }

        func testTablessSessionLinksNavigateSavedThenLiveSessionAndIgnoreUnknownTargets() async throws {
            let tabs = [ComposeTabState(name: "Selected"), ComposeTabState(name: "Destination")]
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs[0].id
            let sessionID = UUID()
            let defaultWorkspace = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            try await Fixture.run(seeds: [defaultWorkspace, workspace]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let windowStates = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("session-link-\(UUID()).json")
                )
                window.windowStatesManager = windowStates
                windowStates.registerWindowState(window)
                defer { windowStates.unregisterWindowState(window) }
                windowStates.loadWindowRestoreSessionIfNeeded()
                let router = AppDeepLinkRouter(windowStatesManager: windowStates, workspaceStore: f.runtime.workspaceStore)
                let switched = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let active = try XCTUnwrap(manager.activeWorkspace)
                let payload = AgentSession(id: sessionID, workspaceID: active.id, composeTabID: tabs[1].id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: active)
                func url(_ endpoint: String, workspaceID: UUID, sessionID: UUID) throws -> URL {
                    try XCTUnwrap(URL(string: "repoprompt-ce://\(endpoint)?workspace_id=\(workspaceID)&session_id=\(sessionID)"))
                }
                try await router.route(url: url("agent/session", workspaceID: active.id, sessionID: UUID()))
                try await router.route(url: url("agent/session", workspaceID: defaultWorkspace.id, sessionID: sessionID))
                XCTAssertEqual(manager.activeWorkspaceID, active.id)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)
                XCTAssertFalse(manager.hasPendingSwitchConfirmation)
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)

                try await router.route(url: url("agent/session", workspaceID: active.id, sessionID: sessionID))
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[1].id)
                XCTAssertEqual(manager.activeAgentSessionID(forTabID: tabs[1].id), sessionID)

                await window.promptManager.switchComposeTab(tabs[0].id)
                try await router.route(url: url("workspace/open", workspaceID: active.id, sessionID: sessionID))
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[1].id)
            }
        }

        func testTablessSessionOpensClosedWorkspaceWithoutSwitchingExistingWindow() async throws {
            let original = Fixture.model(id: Fixture.aardvarkID, name: "Original")
            var destination = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            let tab = ComposeTabState(name: "Destination")
            destination.composeTabs = [tab]
            destination.activeComposeTabID = tab.id
            try await Fixture.run(seeds: [original, destination]) { f in
                let window = f.makeWindow()
                await window.workspaceManager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let switched = await window.workspaceManager.requestWorkspaceSwitch(to: original, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let oldTabID = window.promptManager.activeComposeTabID
                let saved = try XCTUnwrap(window.workspaceManager.workspace(withID: destination.id))
                let session = AgentSession(id: UUID(), workspaceID: saved.id, composeTabID: tab.id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(session, for: saved)
                var opened: WindowState?
                var open: ((MainWindowOpenIntent) -> Void)?
                let registry = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("closed-session-link-\(UUID()).json"),
                    openMainWindow: { open?($0) }
                )
                window.windowStatesManager = registry
                registry.registerWindowState(window)
                open = { intent in
                    let newWindow = f.makeWindow(intent: intent, registry: registry)
                    opened = newWindow
                    registry.registerWindowState(newWindow)
                }
                defer {
                    open = nil
                    if let opened { registry.unregisterWindowState(opened) }
                    registry.unregisterWindowState(window)
                }
                registry.loadWindowRestoreSessionIfNeeded()
                let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(saved.id)&session_id=\(session.id)&window_id=\(window.windowID)"))
                await router.route(url: url)
                XCTAssertEqual(window.workspaceManager.activeWorkspaceID, original.id)
                XCTAssertEqual(window.promptManager.activeComposeTabID, oldTabID)
                let target = try XCTUnwrap(opened)
                XCTAssertEqual(target.workspaceManager.activeWorkspaceID, destination.id)
                XCTAssertEqual(target.promptManager.activeComposeTabID, tab.id)
                XCTAssertEqual(target.agentModeViewModel.sessions[tab.id]?.activeAgentSessionID, session.id)
            }
        }

        func testTablessSessionRestoresStashedTabWithoutAnAttachedRuntime() async throws {
            let original = Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            let selected = ComposeTabState(name: "Selected")
            let sessionID = UUID()
            var tab = ComposeTabState(name: "Stashed")
            tab.activeAgentSessionID = sessionID
            workspace.composeTabs = [selected]
            workspace.activeComposeTabID = selected.id
            workspace.stashedTabs = [StashedTab(tab: tab)]
            var restoredHost: AgentSessionRuntimeHost?
            try await Fixture.run(seeds: [original, workspace]) { f in
                let window = f.makeWindow()
                await window.workspaceManager.awaitInitialized()
                _ = try await f.awaitCaughtUpWithCatalogBaseline(window)
                let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let session = AgentSession(id: sessionID, workspaceID: active.id, composeTabID: tab.id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(session, for: active)
                XCTAssertNil(window.agentModeViewModel.sessions[tab.id])
                let registry = WindowStatesManager.makeForTesting(
                    windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("stashed-session-link-\(UUID()).json")
                )
                window.windowStatesManager = registry
                registry.registerWindowState(window)
                defer { registry.unregisterWindowState(window) }
                registry.loadWindowRestoreSessionIfNeeded()
                let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: f.runtime.workspaceStore)
                let url = try XCTUnwrap(URL(string: "repoprompt-ce://agent/session?workspace_id=\(active.id)&session_id=\(sessionID)"))
                let originalStash = try XCTUnwrap(active.stashedTabs.first)
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                    if id == sessionID { throw CancellationError() }
                }
                await router.route(url: url)
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                XCTAssertEqual(window.promptManager.activeComposeTabID, selected.id)
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.id), [originalStash.id])
                XCTAssertFalse(window.workspaceManager.activeWorkspace?.composeTabs.contains(where: { $0.id == tab.id }) ?? true)
                await window.workspaceManager.awaitOwnSavesForWindowClose()
                let snapshot = await f.runtime.workspaceStore.canonicalWorkspaceSnapshot(active.id)
                let document = try XCTUnwrap(snapshot?.document)
                let persisted = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                    documentBytes: document.documentBytes, fileURL: document.fileURL, preserveUnreadableDocument: false
                )
                XCTAssertEqual(persisted.stashedTabs.map(\.id), [originalStash.id])
                XCTAssertFalse(persisted.composeTabs.contains { $0.id == tab.id })

                await router.route(url: url)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tab.id)
                XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.count, 0)
                XCTAssertEqual(window.agentModeViewModel.sessions[tab.id]?.activeAgentSessionID, sessionID)
                XCTAssertEqual(window.agentModeViewModel.sessions[tab.id]?.hasLoadedPersistedState, true)
                restoredHost = window.agentModeViewModel.runtimeHost
            }
            let host = try XCTUnwrap(restoredHost)
            XCTAssertTrue(host.scope.hasReleasedWriterClaims)
            XCTAssertNil(host.scope.retainedDrain)
        }

        func testTablessSessionRefusesAmbiguousStashesAcrossWindows() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: false)
        }

        func testTablessSessionRefusesASecondStashAppearingDuringHydration() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: true)
        }

        func testTablessSessionRefusesConflictingStashBindings() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: false, requiresRebind: true)
        }

        func testTablessSessionRefusesDuplicateStashWrapperBeforeRestoringAnotherTab() async throws {
            try await assertTablessSessionRefusesAmbiguousStashes(secondWindowArrivesDuringHydration: false, duplicateWrapper: true)
        }

        func testWorkspaceLinkRefusesPreparedOwnerAppearingDuringHydration() async throws {
            final class Registry: PreparedAgentSessionRuntimeRegistry {
                var preparedID: UUID?
                var visits = 0
                var issuedIntents = 0
                var currentIntent: UUID?

                func hasPreparedRuntime(_ sessionID: UUID) -> Bool {
                    preparedID == sessionID
                }

                func claimPreparedRuntimeVisit(_ sessionID: UUID) -> Bool {
                    visits += 1
                    return false
                }

                func finishPreparedRuntimeVisit(_ sessionID: UUID) {}
                func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool) async -> Bool {
                    visits += 1
                    return preparedID != sessionID
                }

                func queuePreparedRuntimeVisit(_ sessionID: UUID, resume: @escaping @MainActor () async -> Void) {
                    visits += 1
                }

                func beginRuntimeVisitIntent(_: UUID) -> UUID? {
                    issuedIntents += 1
                    let intent = UUID()
                    currentIntent = intent
                    return intent
                }

                func isRuntimeVisitIntentCurrent(_: UUID, intent: UUID?) -> Bool {
                    currentIntent == intent
                }

                func beginPreparedOversightPreparation(_ id: UUID) {}
                func endPreparedOversightPreparation(_ id: UUID) {}
                func prepareScopedSavedTarget(_ sessionID: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool {
                    false
                }
            }

            let tabs = [ComposeTabState(name: "Selected"), ComposeTabState(name: "Destination")]
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved workspace")
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs[0].id
            let requestedSessionID = UUID()
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                await manager.awaitInitialized()
                try await f.awaitCaughtUpWithCatalogBaseline(window)
                let switched = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                XCTAssertTrue(switched.didSwitch)
                let active = try XCTUnwrap(manager.activeWorkspace)
                let payload = AgentSession(id: requestedSessionID, workspaceID: active.id, composeTabID: tabs[1].id, name: "Saved", agentKind: AgentProviderKind.claudeCode.rawValue)
                _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: active)
                let bindingBefore = manager.activeAgentSessionID(forTabID: tabs[1].id)
                let registry = Registry()
                window.agentModeViewModel.preparedSessionRuntimes = registry
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                    guard id == requestedSessionID else { return }
                    await MainActor.run { registry.preparedID = id }
                }
                let result = await window.navigateAgentDeepLinkTab(tabs[1].id, sessionID: requestedSessionID, workspaceID: active.id, workspaceLink: true)
                await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook(nil)
                XCTAssertEqual(registry.preparedID, requestedSessionID)
                XCTAssertEqual(registry.visits, 0)
                XCTAssertEqual(result, .blockedByActiveDifferentSession)
                XCTAssertEqual(manager.activeAgentSessionID(forTabID: tabs[1].id), bindingBefore)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[0].id)

                registry.preparedID = nil
                let explicitVisit = await window.navigateAgentDeepLinkTab(tabs[1].id, sessionID: requestedSessionID, workspaceID: active.id)
                XCTAssertEqual(explicitVisit, .routed)
                XCTAssertEqual(window.promptManager.activeComposeTabID, tabs[1].id)
                XCTAssertEqual(registry.issuedIntents, 1, "One explicit route must share its intent across both activation passes")

                registry.preparedID = requestedSessionID
                let visitsBeforeProbe = registry.visits
                _ = await window.agentModeViewModel.ensureSessionReady(tabID: tabs[1].id)
                XCTAssertEqual(registry.visits, visitsBeforeProbe, "Passive readiness must leave a prepared visit to its explicit owner")
                XCTAssertEqual(registry.issuedIntents, 1)

                let tabVisit = await window.navigateAgentDeepLinkTab(tabs[1].id, sessionID: nil, workspaceID: active.id)
                XCTAssertEqual(tabVisit, .blockedByActiveDifferentSession)
                XCTAssertEqual(registry.visits, visitsBeforeProbe + 1, "A tab-only route can still request the saved session handoff")
                XCTAssertEqual(registry.issuedIntents, 2)
            }
        }

        func testSidebarAndOverseerReadTheRunningRetainedSessionWithoutTakingItsWriter() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let sessionID = UUID()
            let lane = ComposeTabState(name: "Running lane", activeAgentSessionID: sessionID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Running lane workspace")
            workspace.composeTabs = [foreground, lane]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let manager = WindowStatesManager.shared
                    await window.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    let original = AgentChatItem(kind: .user, text: "Original lane message", sequenceIndex: 0)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: lane.id, name: lane.name,
                        items: [AgentChatItemPersist(from: original)]
                    ), for: active)

                    manager.sessionLinkHost.beginPreparedOversightPreparation(sessionID)
                    defer { manager.sessionLinkHost.endPreparedOversightPreparation(sessionID) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(sessionID, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: sessionID)
                    let viewModel = window.agentModeViewModel
                    let adopted = await viewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    fixture.ownAgentHostForCleanup(viewModel.runtimeHost)
                    viewModel.setAgentModeActive(true)
                    let store = viewModel.ui.runningSessionTranscript
                    let sidebarUI = viewModel.ui.sessionSidebar
                    @MainActor func projection(_ snapshot: AgentSessionSidebarSnapshot? = nil) -> AgentModeViewModel.SidebarListProjection {
                        viewModel.sidebarListProjection(
                            workspaceID: active.id, composeTabs: active.composeTabs, stashedTabs: active.stashedTabs,
                            currentTabID: foreground.id, sidebarSnapshot: snapshot ?? sidebarUI.snapshot,
                            archivedSessionsExpanded: false, showComposeTabsWithoutAgentSessions: true
                        )
                    }
                    viewModel.syncSidebarUIState(refresh: true)
                    sidebarUI.setSidebarTab(.active)
                    // An unrelated live writer must not become an observation dependency of
                    // a sidebar showing only drafts or a different bound session.
                    let runtime = viewModel.runtimeSessionStore.store
                    let unrelatedChanges = OSAllocatedUnfairLock(initialState: 0)
                    var visits = 0
                    runtime.test_onWriterScopeVisit = { visits += 1 }
                    withObservationTracking {
                        _ = viewModel.memoizedComposeTabMetadataSignatures(for: [foreground])
                        _ = viewModel.memoizedComposeTabMetadataSignatures(for: [
                            ComposeTabState(name: "Other", activeAgentSessionID: UUID())
                        ])
                    } onChange: {
                        unrelatedChanges.withLock { $0 += 1 }
                    }
                    runtime.test_onWriterScopeVisit = nil
                    XCTAssertEqual(visits, 0)
                    let frozen = sidebarUI.snapshot
                    XCTAssertFalse(projection(frozen).filteredSessions.contains { $0.tabID == lane.id })
                    let beforeRun = frozen.rowContentRevision
                    writer.session.isPreparingInitialWorktree = true
                    XCTAssertFalse(viewModel.presentRunningSessionTranscript(tabID: lane.id, expectedSessionID: sessionID, in: active))
                    writer.session.isPreparingInitialWorktree = false

                    let runID = UUID()
                    writer.session.installRunID(runID)
                    writer.session.runState = .running
                    XCTAssertEqual(unrelatedChanges.withLock { $0 }, 0)
                    // The same buffers and snapshot must reflect a writer transition even before
                    // the asynchronous sidebar invalidation runs.
                    let immediate = projection(frozen)
                    let laneRow = immediate.filteredSessions.first { $0.tabID == lane.id }
                    XCTAssertEqual(laneRow?.searchFieldSource.runState, .running)
                    writer.session.selectedAgent = .claudeCode
                    writer.session.selectedModelRaw = "claude-opus-4-6"
                    writer.session.selectedClaudeEffortRaw = "high"
                    var releasedWriter = false
                    defer {
                        if !releasedWriter {
                            writer.session.waitingPrompt = nil
                            writer.session.clearPendingApprovals()
                            _ = writer.session.clearRunID(ifCurrent: runID)
                            writer.session.runState = .completed
                        }
                    }
                    // A projection can read live state before the sidebar has observed the writer.
                    // The first observation seeds the baseline and cannot itself raise a badge.
                    try await AsyncTestWait.waitUntil("the sidebar observes the exact running background writer") {
                        guard let observed = viewModel.sidebarWriters.observed[lane.id] else { return false }
                        return sidebarUI.snapshot.rowContentRevision > beforeRun
                            && viewModel.currentTabID == foreground.id
                            && observed.identity == writer.identity
                            && observed.state == .running
                    }
                    let running = projection()
                    let row = try XCTUnwrap(running.filteredSessions.first { $0.tabID == lane.id })
                    let state = viewModel.sidebarRunState(for: row, in: running)
                    XCTAssertEqual(state, .running)
                    XCTAssertEqual(row.searchFieldSource.runState, .running)
                    // A late initial approval snapshot reconciles the writer before the sidebar
                    // can consume its next change. Back the wait with a real prompt.
                    writer.session.waitingPrompt = "Continue?"
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    let interactions = try XCTUnwrap(writer.scope.installedInteractions)
                    interactions.applyApprovalSnapshot(
                        .init(scope: interactions.approvalScope(for: writer.session), autoEditEnabled: writer.session.autoEditEnabled, pendingReview: nil),
                        to: writer.session
                    )
                    XCTAssertEqual(writer.session.runState, .waitingForUser)
                    try await AsyncTestWait.waitUntil("a background writer requests attention") {
                        sidebarUI.snapshot.attentionRunStateByTabID[lane.id] == .waitingForUser
                    }
                    writer.session.waitingPrompt = nil
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    XCTAssertEqual(writer.session.runState, .running)
                    try await AsyncTestWait.waitUntil("the resumed writer clears its badge") {
                        sidebarUI.snapshot.attentionRunStateByTabID[lane.id] == nil
                    }
                    let route = AgentSessionDeepLinkRoute(workspaceID: workspace.id, tabID: lane.id, sessionID: sessionID)
                    let routed = await window.routeToAgentSession(route, validatedWorkspace: active, canReadRunningTranscript: true)
                    XCTAssertEqual(routed, .routed)
                    XCTAssertNil(store.transcript, "Active-tab retained sessions should open in-pane instead of the read-only modal sheet")
                    XCTAssertEqual(window.promptManager.activeComposeTabID, lane.id)
                    let overseerProjection = try XCTUnwrap(viewModel.ui.sharedSession.current)
                    XCTAssertEqual(overseerProjection.tabID, lane.id)
                    XCTAssertTrue(overseerProjection.isRetainedSession)
                    XCTAssertEqual(overseerProjection.transcript.snapshot?.workingRows.first?.text, original.text)
                    XCTAssertEqual(overseerProjection.transcript.snapshot?.effortDisplayName, "High")

                    // Switching away detaches the projection while leaving the running writer untouched.
                    await window.promptManager.switchComposeTab(foreground.id)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, foreground.id)
                    XCTAssertNil(viewModel.ui.sharedSession.current)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertEqual(writer.session.runID, runID)

                    let sidebar = AgentSidebarActiveRowActions()
                    sidebar.bind(agentModeVM: viewModel, promptManager: window.promptManager)
                    sidebar.select(.init(
                        session: row, workspaceID: workspace.id, isActive: false, runState: state,
                        attentionRunState: nil, oversight: .none, isSelected: false, showsSelectionPresentation: false,
                        isInteractionEnabled: true, commandProgressKind: nil
                    ))
                    try await AsyncTestWait.waitUntil("sidebar opens the retained session in-pane") {
                        viewModel.ui.sharedSession.current?.tabID == lane.id
                    }
                    XCTAssertNil(store.transcript, "Clicking a running active-tab session in the sidebar must not pop up the read-only modal")
                    XCTAssertEqual(window.promptManager.activeComposeTabID, lane.id)
                    let sidebarProjection = try XCTUnwrap(viewModel.ui.sharedSession.current)
                    XCTAssertEqual(sidebarProjection.transcript.snapshot?.workingRows.first?.text, original.text)

                    let reader = sidebarProjection.transcript
                    let prefix = "Reply while"
                    let suffix = " the reader is open"
                    @MainActor func flushAssistantText(_ text: String) {
                        writer.scope.stream.enqueueAssistantDelta(text, session: writer.session)
                        writer.scope.stream.flushPendingAssistantDelta(writer.session)
                    }
                    flushAssistantText(prefix)
                    XCTAssertEqual(writer.session.items.last?.text, prefix)
                    XCTAssertEqual(writer.session.items.last?.isStreaming, true)
                    try await AsyncTestWait.waitUntil("partial assistant text reaches the in-pane projection without a run state change") {
                        reader.snapshot?.workingRows.last?.text == prefix && reader.snapshot?.runState == .running
                    }
                    flushAssistantText(suffix)
                    let approval = AgentApprovalRequest(
                        requestID: .acp("transcript-approval"),
                        method: "session/request_permission",
                        kind: .commandExecution,
                        threadID: "transcript-thread",
                        turnID: "transcript-turn",
                        itemID: "transcript-tool",
                        plainApproveAvailable: true
                    )
                    writer.session.enqueuePendingApproval(approval)
                    AgentSessionInteractionRuntime.reconcileInteractiveRunState(writer.session)
                    try await AsyncTestWait.waitUntil("the completed chunk and pending approval reach the projection") {
                        guard reader.snapshot?.workingRows.last?.text == prefix + suffix,
                              reader.snapshot?.runState == .waitingForApproval,
                              case let .approval(pending, _) = reader.snapshot?.pendingInteraction
                        else { return false }
                        return pending == approval
                    }
                    XCTAssertEqual(viewModel.sidebarRunState(for: row, in: projection()), .waitingForApproval)
                    XCTAssertNil(sidebarUI.snapshot.attentionRunStateByTabID[lane.id])
                    // Resolving the approval in-pane delegates directly to the writer's interaction runtime.
                    let carriers = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    let duplicate = ComposeTabState(name: "Stash", activeAgentSessionID: sessionID)
                    XCTAssertTrue(window.workspaceManager.replaceComposeTabCarriers(
                        workspaceID: workspace.id, composeTabs: carriers.composeTabs,
                        stashedTabs: carriers.stashedTabs + [StashedTab(tab: duplicate)]
                    ))
                    XCTAssertFalse(AgentWindowSessionProjection.canPresent(viewModel, tabID: lane.id, expectedSessionID: sessionID))
                    XCTAssertNil(viewModel.sidebarWriters.resolve(in: viewModel, tabID: lane.id, sessionID: sessionID))
                    sidebarProjection.submitApprovalDecision(requestID: approval.id, decision: .decline)
                    XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                    XCTAssertTrue(window.workspaceManager.replaceComposeTabCarriers(
                        workspaceID: workspace.id, composeTabs: carriers.composeTabs, stashedTabs: carriers.stashedTabs
                    ))
                    let resolver = viewModel.ui.sharedSession.resolveActions
                    viewModel.ui.sharedSession.resolveActions = { _, _ in nil }
                    sidebarProjection.submitApprovalDecision(requestID: approval.id, decision: .decline)
                    XCTAssertEqual(writer.session.pendingApproval?.id, approval.id)
                    viewModel.ui.sharedSession.resolveActions = resolver
                    sidebarProjection.submitApprovalDecision(requestID: approval.id, decision: .accept)
                    try await AsyncTestWait.waitUntil("in-pane approval decision clears the pending approval") {
                        writer.session.pendingApproval == nil && reader.snapshot?.pendingInteraction == nil && reader.snapshot?.runState == .running
                    }

                    XCTAssertNil(viewModel.sessions[lane.id])
                    XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                    XCTAssertFalse(writer.scope.isRetiring)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertEqual(writer.session.runID, runID)

                    XCTAssertTrue(writer.session.runLifecycle.beginTerminalCommit())
                    var publishedAfterBarrier = false
                    let barrierObservation = writer.scope.presentation.observeTranscriptChanges(for: writer.session) {
                        if !writer.session.terminalCommitInProgress { publishedAfterBarrier = true }
                    }
                    defer { barrierObservation.cancel() }
                    writer.scope.stream.endActiveAssistantSegment(writer.session)
                    XCTAssertEqual(writer.session.items.last?.isStreaming, false)
                    writer.session.clearPendingApprovals()
                    _ = writer.session.clearRunID(ifCurrent: runID)
                    writer.session.runState = .completed
                    writer.session.runLifecycle.completeTerminalCommit()
                    XCTAssertTrue(publishedAfterBarrier, "The reader must get a fresh event when the terminal barrier releases")
                    try await AsyncTestWait.waitUntil("reader sees the settled reply and completion") {
                        reader.snapshot?.workingRows.last?.text == prefix + suffix && reader.snapshot?.runState == .completed
                    }
                    releasedWriter = true
                }
            }
        }

        func testSharedSubagentQuestionOpensAcrossWorkspacesAndDraftFollowsTheExactSuccessor() async throws {
            try await verifySharedSessionHandoff(childSelectedOnEntry: false, lateCleanup: false)
            try await verifySharedSessionHandoff(childSelectedOnEntry: true, lateCleanup: true)
        }

        func testSharedQuestionDoesNotRevealAfterChangingTabsDuringProjection() async throws {
            try await verifySharedSessionHandoff(childSelectedOnEntry: false, lateCleanup: false, switchDuringLoad: true)
        }

        func testOverseerOpensIdleHistoryNormallyAndReadsExactRunningHistory() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let currentID = UUID()
            let idleID = UUID()
            let runningID = UUID()
            let carrier = ComposeTabState(name: "Current chat", activeAgentSessionID: currentID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Historical session workspace")
            workspace.composeTabs = [foreground, carrier]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let manager = WindowStatesManager.shared
                    await window.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    let switched = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    for (sessionID, title) in [(currentID, "Current chat"), (idleID, "Idle history"), (runningID, "Running history")] {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: sessionID, workspaceID: workspace.id, composeTabID: carrier.id, name: title,
                            items: [AgentChatItemPersist(from: .user(title, sequenceIndex: 0))]
                        ), for: active)
                    }

                    let idleRoute = AgentSessionDeepLinkRoute(workspaceID: workspace.id, tabID: carrier.id, sessionID: idleID)
                    let idle = await window.routeToAgentSession(idleRoute, validatedWorkspace: active, canReadRunningTranscript: true)
                    XCTAssertEqual(idle, .routed)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, carrier.id)
                    let viewModel = window.agentModeViewModel
                    fixture.ownAgentHostForCleanup(viewModel.runtimeHost)
                    let idleSession = try XCTUnwrap(viewModel.sessions[carrier.id])
                    XCTAssertEqual(idleSession.activeAgentSessionID, idleID)
                    XCTAssertNil(viewModel.ui.runningSessionTranscript.transcript)
                    await window.workspaceManager.debugDrainScheduledSaves()

                    manager.sessionLinkHost.beginPreparedOversightPreparation(runningID)
                    defer { manager.sessionLinkHost.endPreparedOversightPreparation(runningID) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(runningID, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: runningID)
                    let runID = UUID()
                    writer.session.installRunID(runID)
                    writer.session.runState = .running
                    defer {
                        _ = writer.session.clearRunID(ifCurrent: runID)
                        writer.session.runState = .completed
                    }

                    let runningRoute = AgentSessionDeepLinkRoute(workspaceID: workspace.id, tabID: carrier.id, sessionID: runningID)
                    let running = await window.routeToAgentSession(runningRoute, validatedWorkspace: active, canReadRunningTranscript: true)
                    XCTAssertEqual(running, .routed)
                    let reader = try XCTUnwrap(viewModel.ui.runningSessionTranscript.transcript)
                    try await AsyncTestWait.waitUntil("the running history reader publishes its initial snapshot") {
                        reader.snapshot != nil
                    }
                    XCTAssertTrue(viewModel.ui.runningSessionTranscript.transcript === reader)
                    XCTAssertEqual(viewModel.ui.runningSessionTranscript.transcript?.snapshot?.workingRows.first?.text, "Running history")
                    XCTAssertTrue(viewModel.sessions[carrier.id] === idleSession)
                    XCTAssertEqual(idleSession.activeAgentSessionID, idleID)
                    XCTAssertEqual(writer.session.runID, runID)
                    XCTAssertTrue(writer.isCurrent)
                    XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                }
            }
        }

        func testDetachedChildProjectsLineageBeforeAndAfterItsFirstSave() async throws {
            let parentID = UUID()
            let parent = ComposeTabState(name: "Parent", activeAgentSessionID: parentID)
            let peerForeground = ComposeTabState(name: "Peer foreground")
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Detached children")
            workspace.composeTabs = [parent, peerForeground]
            workspace.activeComposeTabID = parent.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let peer = fixture.makeWindow()
                    let manager = window.workspaceManager
                    let vm = window.agentModeViewModel
                    // Establish both catalog subscriptions before either window changes the workspace.
                    await manager.awaitInitialized()
                    await peer.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    try await fixture.awaitCaughtUpWithCatalogBaseline(peer)
                    let registered = try XCTUnwrap(manager.workspace(withID: workspace.id))
                    _ = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(id: parentID, workspaceID: workspace.id, composeTabID: parent.id, name: parent.name), for: registered
                    )
                    let opened = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(opened.didSwitch)
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    vm.setAgentModeActive(true)
                    let host = vm.runtimeHost
                    fixture.ownAgentHostForCleanup(host)
                    let source = await vm.ensureSessionReady(tabID: parent.id, reconnectActiveProviders: false, expectedWorkspaceID: workspace.id)
                    XCTAssertEqual(source.activeAgentSessionID, parentID)
                    XCTAssertTrue(source.qualifiedRestorationReadiness.isAuthoritative)
                    try await AsyncTestWait.waitUntil("parent index and initial selection settled") {
                        vm.sessionListCacheReady && vm.sessionIndexStore.sidebarRestoreBaseline == nil
                    }
                    let runID = UUID()
                    source.installRunID(runID)
                    defer { _ = source.clearRunID(ifCurrent: runID) }
                    let switched = await peer.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(switched.didSwitch)
                    let peerVM = peer.agentModeViewModel
                    let ready = await peerVM.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(ready)
                    fixture.ownAgentHostForCleanup(peerVM.runtimeHost)
                    peerVM.setAgentModeActive(true)
                    // The shared parent has no local hydration attempt in this window. Selecting a
                    // different tab settles the initial selection while the index finishes normally.
                    await peer.promptManager.switchComposeTab(peerForeground.id)
                    XCTAssertEqual(peer.promptManager.activeComposeTabID, peerForeground.id)
                    XCTAssertNil(peerVM.sessions[parent.id])
                    try await AsyncTestWait.waitUntil("peer index settled") {
                        peerVM.sessionListCacheReady && peerVM.sessionIndexStore.sidebarRestoreBaseline == nil
                    }
                    XCTAssertEqual(peerVM.ownerValidatedSessionIndex[parentID]?.tabID, parent.id)
                    // Finish the peer's foreground change before pausing its replica.
                    try await fixture.acknowledgeWindowObservers(peer)
                    await peer.workspaceManager.debugDrainScheduledSaves()
                    await peer.workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                    // Pause only the peer's carrier feed. It must receive the save first.
                    let bridge = try XCTUnwrap(peer.domainWorkspacePresentationBridgeForTesting)
                    await bridge.stopAndJoinForTesting()
                    let admission = try await childAdmission(host: host, source: source, tab: parent, workspaceID: workspace.id, runID: runID)
                    let child = try await AgentHostSessionCreation.publish(from: admission, name: "Detached")
                    let id = child.command.identity.sessionID
                    let session = child.command.writer.session
                    fixture.ownSavedHostForCleanup(child.host, sessionID: id)
                    let owners = WindowStatesManager.shared.sessionLinkHost
                    do {
                        // Production retains control across configuration. Keep this idle
                        // fixture's writer until the peer has observed both saves.
                        owners.beginPreparedOversightPreparation(id)
                        defer { owners.endPreparedOversightPreparation(id) }
                        try await AsyncTestWait.waitUntil("source window projects the published child carrier", timeout: 15) {
                            guard let active = manager.activeWorkspace, active.id == workspace.id else { return false }
                            return active.composeTabs.contains { $0.id == session.tabID && $0.activeAgentSessionID == id }
                        }
                        let tabs = try XCTUnwrap(manager.activeWorkspace?.composeTabs)
                        XCTAssertNil(vm.ownerValidatedSessionIndex[id])
                        let row = try XCTUnwrap(vm.agentChatsSidebarSessions(for: tabs).first { $0.sessionID == id })
                        XCTAssertEqual(row.parentSessionID, parentID)
                        XCTAssertEqual(row.depth, 1)
                        await window.promptManager.switchComposeTab(session.tabID)
                        let reader = try XCTUnwrap(vm.ui.sharedSession.current?.transcript)
                        XCTAssertTrue(reader.isLoading)
                        XCTAssertNil(reader.snapshot)
                        let configured = try await child.commitConfiguredCreation()
                        XCTAssertEqual(configured.writer.identity, child.command.writer.identity)
                        let committedRow = try XCTUnwrap(vm.agentChatsSidebarSessions(for: tabs).first { $0.sessionID == id })
                        XCTAssertEqual(committedRow.parentSessionID, parentID)
                        XCTAssertEqual(committedRow.depth, 1)
                        try await AsyncTestWait.waitUntil("configured child leaves loading") { reader.snapshot != nil }
                        XCTAssertEqual(vm.ownerValidatedSessionIndex[id]?.parentSessionID, parentID)
                        XCTAssertNil(peer.workspaceManager.composeTab(with: session.tabID))
                        XCTAssertEqual(peerVM.ownerValidatedSessionIndex[id]?.parentSessionID, parentID)
                        XCTAssertEqual(peerVM.sessionIndexStore.sessionIndexEntriesApplyingLocalOverlay(to: [:])[id]?.parentSessionID, parentID)
                        // A lagging peer can also know the tab before it learns the binding.
                        let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                        let empty = ComposeTabState(id: session.tabID, name: "Empty")
                        peer.workspaceManager.workspaces[peerIndex].composeTabs.append(empty)
                        session.runState = .completed
                        session.isDirty = true
                        try await child.host.scope.persistence.flushSaveRequired(writer: configured.writer).get()
                        XCTAssertNotNil(peerVM.ui.peerSessionIndex.pendingPeerBindings[session.tabID])
                        XCTAssertNotEqual(peerVM.ownerValidatedSessionIndex[id]?.lastRunStateRaw, AgentSessionRunState.completed.rawValue)
                        bridge.start()
                        try await AsyncTestWait.waitUntil("peer carrier projected after save") {
                            peer.workspaceManager.composeTab(with: session.tabID)?.activeAgentSessionID == id
                                && peerVM.ownerValidatedSessionIndex[id]?.lastRunStateRaw == AgentSessionRunState.completed.rawValue
                        }
                        XCTAssertNil(vm.sessions[session.tabID])
                        XCTAssertTrue(child.command.writer.isCurrent)
                    } catch {
                        await child.discardIfProvisional()
                        throw error
                    }
                    let drain = owners.startSavedHostRetirement(child.host, sessionID: id, destructive: false)
                    let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    XCTAssertEqual(outcome, .released)
                    let rows = vm.agentChatsSidebarSessions(for: window.promptManager.currentComposeTabs)
                    XCTAssertEqual(rows.first { $0.sessionID == id }?.depth, 1)
                    let peerRows = peerVM.agentChatsSidebarSessions(for: peer.promptManager.currentComposeTabs)
                    XCTAssertEqual(peerRows.first { $0.sessionID == id }?.depth, 1)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, session.tabID)
                    try await AsyncTestWait.waitUntil("released child hydrates without reselecting the tab") {
                        vm.sessions[session.tabID]?.qualifiedRestorationReadiness.isAuthoritative == true
                    }
                    XCTAssertFalse(child.command.writer.isCurrent)
                    XCTAssertEqual(vm.sessions[session.tabID]?.activeAgentSessionID, id)
                    XCTAssertEqual(vm.sessions[session.tabID]?.parentSessionID, parentID)
                    XCTAssertNil(vm.ui.sharedSession.current)
                }
            }
        }

        func testUnopenedManagedLaneKeepsPeerIndexIsolatedAndOpensInteractively() async throws {
            let workspace = Fixture.model(id: Fixture.requestedID, name: "Managed lanes")
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let peer = fixture.makeWindow(), local = fixture.makeWindow()
                    for window in [peer, local] {
                        await window.workspaceManager.awaitInitialized()
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                        let opened = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                        XCTAssertTrue(opened.didSwitch)
                        let vm = window.agentModeViewModel
                        let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                        XCTAssertTrue(adopted)
                        vm.setAgentModeActive(true)
                        fixture.ownAgentHostForCleanup(vm.runtimeHost)
                    }
                    let peerVM = peer.agentModeViewModel
                    try await AsyncTestWait.waitUntil("earlier workspace replica has settled") {
                        peerVM.sessionListCacheReady && peerVM.sessionIndexStore.sidebarRestoreBaseline == nil
                    }
                    let peerIndex = peerVM.ownerValidatedSessionIndex
                    local.apiSettingsViewModel.isOpenCodeConnected = true
                    let host = local.agentModeViewModel.runtimeHost
                    let models = try XCTUnwrap(host.workspaceActivation?.modelAvailability)
                    let creator = UUID()
                    let result = try await host.createManagedLane(
                        workspaceID: workspace.id, creatorSessionID: creator, sessionName: "Independent lane",
                        selection: .init(
                            role: .pair, agentRaw: "openCode", modelRaw: AgentModelCatalog.defaultModelRaw(for: .openCode, availability: models),
                            reasoningEffortRaw: nil, modelParameterSelections: []
                        ), authorizesPublication: { true }
                    )
                    guard case let .created(id, tabID, _) = result else { return XCTFail("Lane creation did not commit") }
                    let lane = try XCTUnwrap(host.scope.sessions[tabID])
                    XCTAssertEqual(lane.createdByOverseerSessionID, creator)
                    XCTAssertNil(lane.parentSessionID)
                    try await fixture.awaitCaughtUpWithCatalogBaseline(peer)
                    XCTAssertEqual(peer.workspaceManager.composeTab(with: tabID)?.activeAgentSessionID, id)
                    XCTAssertNil(peerVM.sessions[tabID])
                    XCTAssertEqual(peerVM.ownerValidatedSessionIndex, peerIndex)
                    for window in [local, peer] {
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                        await window.promptManager.switchComposeTab(tabID)
                        XCTAssertNil(window.agentModeViewModel.ui.sharedSession.unavailableTabID)
                    }
                    XCTAssertEqual(local.agentModeViewModel.sessions[tabID]?.activeAgentSessionID, id)
                    XCTAssertEqual(peer.agentModeViewModel.ui.sharedSession.current?.tabID, tabID)
                    XCTAssertNil(peer.agentModeViewModel.sessions[tabID])
                }
            }
        }

        func testRetainedChildDetailFollowsTheExactWriterThroughTerminalCommit() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let id = UUID()
            let child = ComposeTabState(name: "Child", activeAgentSessionID: id)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Retained child")
            workspace.composeTabs = [foreground, child]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let window = fixture.makeWindow()
                    let vm = window.agentModeViewModel
                    let manager = WindowStatesManager.shared
                    await window.workspaceManager.awaitInitialized()
                    try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                    let opened = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                    XCTAssertTrue(opened.didSwitch)
                    let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(adopted)
                    vm.setAgentModeActive(true)
                    let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    XCTAssertEqual(active.id, workspace.id)
                    let message = AgentChatItem(kind: .user, text: "Retained child message", sequenceIndex: 0)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: id, workspaceID: workspace.id, composeTabID: child.id, name: child.name,
                        items: [AgentChatItemPersist(from: message)], parentSessionID: UUID()
                    ), for: active)
                    manager.sessionLinkHost.beginPreparedOversightPreparation(id)
                    defer { manager.sessionLinkHost.endPreparedOversightPreparation(id) }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(id, isStillAuthorized: { true }).get()
                    try fixture.ownSavedHostForCleanup(XCTUnwrap(writer.scope.executableHost), sessionID: id)
                    let peerUpdates = PassthroughSubject<Void, Never>()
                    vm.ui.sharedSession.carrierChanges = peerUpdates.eraseToAnyPublisher()
                    vm.ui.sharedSession.resolveActions = { _, _ in nil }
                    for state in [AgentSessionRunState.running, .completed, .failed, .cancelled] {
                        writer.session.runState = state
                        await window.promptManager.switchComposeTab(child.id)
                        let reader = try XCTUnwrap(vm.ui.sharedSession.current?.transcript)
                        try await AsyncTestWait.waitUntil("the retained child reader publishes its initial snapshot") {
                            reader.snapshot != nil
                        }
                        XCTAssertTrue(vm.ui.sharedSession.current?.transcript === reader)
                        XCTAssertEqual(reader.snapshot?.workingRows.first?.text, message.text)
                        XCTAssertEqual(reader.snapshot?.runState, state)
                        XCTAssertEqual(vm.ui.sharedSession.current?.hasInteractiveRoute, false)
                        if state == .running {
                            let snapshot = reader.snapshot
                            peerUpdates.send()
                            let updates = OSAllocatedUnfairLock(initialState: 0)
                            @MainActor
                            func observeRoute() {
                                withObservationTracking {
                                    _ = vm.ui.sharedSession.current?.hasInteractiveRoute
                                } onChange: {
                                    updates.withLock { $0 += 1 }
                                }
                            }
                            observeRoute()
                            peerUpdates.send()
                            XCTAssertEqual(updates.withLock { $0 }, 0, "An unchanged route should not invalidate the composer")
                            vm.ui.sharedSession.resolveActions = { _, _ in
                                .init(submit: { _, _ in .blocked(message: "Not submitted") }, stop: { _ in false })
                            }
                            peerUpdates.send()
                            XCTAssertEqual(updates.withLock { $0 }, 1)
                            XCTAssertEqual(vm.ui.sharedSession.current?.hasInteractiveRoute, true)
                            observeRoute()
                            vm.ui.sharedSession.resolveActions = { _, _ in nil }
                            peerUpdates.send()
                            XCTAssertEqual(updates.withLock { $0 }, 2)
                            XCTAssertEqual(vm.ui.sharedSession.current?.hasInteractiveRoute, false)
                            XCTAssertEqual(reader.snapshot, snapshot)
                        }
                        XCTAssertNil(vm.sessions[child.id])
                        XCTAssertTrue(writer.isCurrent)
                        XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
                        await window.promptManager.switchComposeTab(foreground.id)
                        XCTAssertNil(vm.ui.sharedSession.current)
                    }
                    XCTAssertTrue(writer.session.runLifecycle.beginTerminalCommit())
                    await window.promptManager.switchComposeTab(child.id)
                    let loading = vm.ui.sharedSession.current?.transcript
                    XCTAssertTrue(loading?.isLoading == true)
                    XCTAssertNil(loading?.snapshot)
                    writer.session.runLifecycle.completeTerminalCommit()
                    try await AsyncTestWait.waitUntil("terminal rows visible after barrier release") {
                        loading?.snapshot?.workingRows.first?.text == message.text
                    }
                    let registry = AgentSessionDeletionRegistry.shared
                    let attempt = try registry.beginDurableDeletion(sessionID: id)
                    vm.onTabChanged(child.id)
                    XCTAssertEqual(vm.ui.sharedSession.unavailableTabID, child.id)
                    XCTAssertNil(vm.ui.sharedSession.current?.transcript)
                    registry.didFailDurableDeletion(attempt)
                    try await AsyncTestWait.waitUntil("failed deletion restores the selected reader") {
                        vm.ui.sharedSession.current?.transcript != nil
                    }
                    let reader = try XCTUnwrap(vm.ui.sharedSession.current?.transcript)
                    XCTAssertEqual(reader.snapshot?.workingRows.first?.text, message.text)
                    let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                    window.workspaceManager.workspaces[index].composeTabs[1].activeAgentSessionID = UUID()
                    try await AsyncTestWait.waitUntil("rebound carrier loses access to the original rows") { reader.snapshot == nil }
                    window.workspaceManager.workspaces[index].composeTabs[1].activeAgentSessionID = id
                    try await AsyncTestWait.waitUntil("restored carrier revalidates the exact writer") {
                        reader.snapshot?.workingRows.first?.text == message.text
                    }
                    let duplicate = StashedTab(tab: ComposeTabState(name: "Stale copy", activeAgentSessionID: id))
                    window.workspaceManager.workspaces[index].stashedTabs.append(duplicate)
                    vm.onTabChanged(child.id)
                    XCTAssertEqual(vm.ui.sharedSession.unavailableTabID, child.id)
                    XCTAssertNil(vm.ui.sharedSession.current)
                    window.workspaceManager.workspaces[index].stashedTabs.removeAll { $0.id == duplicate.id }
                    try await AsyncTestWait.waitUntil("removing a duplicate restores the reader without another writer event") {
                        vm.ui.sharedSession.current?.transcript.snapshot?.workingRows.first?.text == message.text
                    }
                    XCTAssertTrue(writer.isCurrent)
                }
            }
        }

        func testSavedHostVisitResumesLatestPresenterOnlyAfterExplicitFailedSaveRecovery() async throws {
            let foreground = ComposeTabState(name: "Foreground")
            let targetID = UUID()
            let carrier = ComposeTabState(name: "Deferred saved visit", activeAgentSessionID: targetID)
            var workspace = Fixture.model(id: Fixture.requestedID, name: "Saved visit workspace")
            workspace.composeTabs = [foreground]
            workspace.stashedTabs = [StashedTab(tab: carrier)]
            workspace.activeComposeTabID = foreground.id
            try await Fixture.run(seeds: [Fixture.model(id: Fixture.defaultID, name: "Default", isSystem: true), workspace]) { fixture in
                try await fixture.withScopedRuntime {
                    let manager = WindowStatesManager.shared
                    let first = fixture.makeWindow(), latest = fixture.makeWindow()
                    for window in [first, latest] {
                        await window.workspaceManager.awaitInitialized()
                        try await fixture.awaitCaughtUpWithCatalogBaseline(window)
                        let result = await window.workspaceManager.requestWorkspaceSwitch(to: workspace, silent: true)
                        XCTAssertTrue(result.didSwitch)
                        window.agentModeViewModel.preparedSessionRuntimes = manager.sessionLinkHost
                        XCTAssertEqual(window.promptManager.activeComposeTabID, foreground.id)
                    }
                    let active = try XCTUnwrap(latest.workspaceManager.activeWorkspace)
                    let file = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: targetID, workspaceID: workspace.id, composeTabID: carrier.id, name: "Saved payload title",
                        items: [AgentChatItemPersist(from: AgentChatItem(kind: .assistant, text: "Original durable transcript", sequenceIndex: 0))]
                    ), for: active)
                    manager.sessionLinkHost.beginPreparedOversightPreparation(targetID)
                    var holdingPreparation = true
                    @MainActor func releasePreparation() {
                        if holdingPreparation {
                            holdingPreparation = false
                            manager.sessionLinkHost.endPreparedOversightPreparation(targetID)
                        }
                    }
                    defer { releasePreparation() }
                    let writer = try await manager.sessionLinkHost.prepareSavedOversightTarget(targetID, isStillAuthorized: { true }).get()
                    let host = try XCTUnwrap(writer.scope.executableHost)
                    fixture.ownSavedHostForCleanup(host, sessionID: targetID)
                    let links = try XCTUnwrap(host.scope.linkExecution)
                    let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: carrier.id))
                    let candidate = try XCTUnwrap(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: true))
                    XCTAssertEqual(candidate.displayName, "Saved payload title")
                    XCTAssertEqual(candidate.locationLabel, "\(workspace.name) (main)")
                    XCTAssertNil(manager.sessionLinkHost.agentSessionLinkCandidate(for: endpoint, includeLocation: false)?.locationLabel)
                    let parent = UUID()
                    do {
                        let firstVisit = await first.navigateAgentDeepLinkTab(carrier.id, sessionID: targetID, workspaceID: workspace.id)
                        XCTAssertEqual(firstVisit, .blockedByActiveDifferentSession)
                        XCTAssertTrue(writer.scope.executableHost === host)
                        XCTAssertFalse(writer.scope.isRetiring, "A visit cannot retire an admitted preparation")
                        XCTAssertNil(first.agentModeViewModel.sessions[carrier.id])
                        try FileManager.default.removeItem(at: file)
                        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                        writer.session.organizationalParentID = parent
                        writer.session.isDirty = true
                        releasePreparation()
                        try await AsyncTestWait.waitUntil("saved host drain reached retained failure") {
                            if case .retained? = writer.scope.retainedDrain?.outcome { return true }
                            return false
                        }
                        let drain = try XCTUnwrap(writer.scope.retainedDrain)
                        XCTAssertFalse(host.route.isClosing)
                        XCTAssertFalse(writer.scope.hasReleasedWriterClaims)
                        let secondVisit = await latest.navigateAgentDeepLinkTab(carrier.id, sessionID: targetID, workspaceID: workspace.id)
                        XCTAssertEqual(secondVisit, .blockedByActiveDifferentSession)
                        XCTAssertTrue(writer.scope.retainedDrain === drain)
                        XCTAssertEqual(first.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertEqual(latest.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertNil(latest.agentModeViewModel.sessions[carrier.id])
                        try FileManager.default.removeItem(at: file)
                        let warningID = AppAgentSessionLinkHost.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString
                        await manager.sessionLinkHost.retryRetainedAgentHostDrain(warningID: warningID)
                        try await AsyncTestWait.waitUntil("latest deferred visit attaches the durable transcript") {
                            latest.promptManager.activeComposeTabID == carrier.id
                                && latest.agentModeViewModel.sessions[carrier.id]?.permitsBoundOperationAndSave == true
                        }
                        XCTAssertEqual(first.promptManager.activeComposeTabID, foreground.id)
                        XCTAssertNil(first.agentModeViewModel.sessions[carrier.id])
                        fixture.ownAgentHostForCleanup(latest.agentModeViewModel.runtimeHost)
                        let reattached = try XCTUnwrap(latest.agentModeViewModel.sessions[carrier.id])
                        XCTAssertFalse(reattached === writer.session)
                        XCTAssertEqual(reattached.activeAgentSessionID, targetID)
                        XCTAssertEqual(reattached.organizationalParentID, parent)
                        XCTAssertNil(reattached.activeRunOwnership)
                        XCTAssertTrue(writer.scope.hasReleasedWriterClaims)
                        XCTAssertTrue(host.route.isClosing)
                        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: targetID, for: active)
                        XCTAssertEqual(saved?.organizationalParentID, parent)
                        XCTAssertEqual(drain.outcome, .released)
                    } catch {
                        releasePreparation()
                        if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                            try? FileManager.default.removeItem(at: file)
                        }
                        let drain = host.beginFinalShutdown()
                        drain.attemptRecovery()
                        _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                        throw error
                    }
                }
            }
        }

        // MARK: Off-main catalog preparation and its new suspension boundary

        func testInitialCatalogSurvivesRepeatedLocalWitnessChangesWithStaleLegacyIndex() async throws {
            try await Fixture.run { f in
                let system = try XCTUnwrap(Fixture.standardSeeds.first { $0.id == Fixture.defaultID })
                try f.writeLegacyIndex([system])
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                XCTAssertTrue(manager.workspaces.isEmpty, "authority-backed init skips synchronous legacy corpus load")
                manager.workspaces = [system]
                XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { wasOnMainThread in
                    XCTAssertFalse(wasOnMainThread)
                    preparations += 1
                    manager.markWorkspaceDirty(workspaceID: Fixture.defaultID)
                }
                window.restartDomainWorkspaceProjectionForTesting()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .full)
                XCTAssertEqual(accepted.catalogReceipt?.completeness, .complete)
                XCTAssertEqual(Set(manager.workspaces.map(\.id)), Fixture.standardIDs)
                XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
                XCTAssertTrue(manager.isWorkspaceAvailableForWindowRestoration(Fixture.requestedID))
                XCTAssertNil(manager.workspaceChooserPresentation.failure)
                XCTAssertEqual(preparations, 1, "local witness changes must not discard immutable canonical decodes")
                XCTAssertEqual(try f.legacyIDs(), [Fixture.defaultID], "restoration readiness must come from the authority, not an index rewrite")
            }
        }

        func testProgrammaticWorkspaceRoutingJoinsCatalogAfterFastDefaultInitialization() async throws {
            try await Fixture.run { f in
                let window = f.makeWindow()
                let manager = window.workspaceManager
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("first catalog projection held before applying")
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    entered.fire()
                    await gate.wait()
                }
                try await f.wait(entered)
                await manager.awaitInitialized()
                XCTAssertNil(manager.activeWorkspaceID)
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID))

                let route = f.startOwned {
                    await window.awaitWorkspaceRoutingReadiness()
                    return manager.workspace(withID: Fixture.requestedID)
                }
                let cancelledRoute = f.startOwned {
                    await window.awaitWorkspaceRoutingReadiness()
                    return Task.isCancelled
                }
                try await AsyncTestWait.waitUntil("both routes join the held initial catalog") {
                    bridge.initialProjectionWaiterCountForTesting == 2
                }
                cancelledRoute.cancel()
                try await AsyncTestWait.waitUntil("cancellation releases only its route") {
                    bridge.initialProjectionWaiterCountForTesting == 1
                }
                let wasCancelled = await cancelledRoute.value
                XCTAssertTrue(wasCancelled)
                XCTAssertNil(manager.workspace(withID: Fixture.requestedID))

                gate.release()
                let target = await route.value
                let workspace = try XCTUnwrap(target)
                XCTAssertEqual(workspace.id, Fixture.requestedID)
                let activation = await manager.requestWorkspaceSwitch(to: workspace, saveState: true)
                XCTAssertTrue(activation.didSwitch)
                XCTAssertEqual(manager.activeWorkspaceID, Fixture.requestedID)
            }
        }

        func testCatalogPreparationCannotOverwriteNewerPointObservedHealthWithoutRevisionChange() async throws {
            try await Fixture.run { f in
                let (window, manager, _, events) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let initial = await f.runtime.workspaceStore.snapshot()
                let original = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                let gate = f.makeGate()
                let entered = Signal("canonical preparation held before health-only authority change")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    guard preparations == 1 else { return }
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)

                try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                _ = await f.runtime.workspaceStore.reloadExternalChanges()
                let latest = await f.runtime.workspaceStore.snapshot()
                let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                XCTAssertEqual(degraded.revisions, original.revisions)
                XCTAssertEqual(degraded.document.contentDigest, original.document.contentDigest)
                XCTAssertEqual(latest.catalogRevision, initial.catalogRevision)
                XCTAssertGreaterThan(latest.publicationSequence, initial.publicationSequence)
                manager.applyDomainAuthorityBaseline(
                    workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                    digest: degraded.document.contentDigest, health: degraded.health,
                    catalogRevision: latest.catalogRevision
                )
                var acceptedHealth: [DomainAuthorityHealth?] = []
                let observation = bridge.projectionObservationPublisherForTesting.sink { event in
                    guard case .applied = event else { return }
                    acceptedHealth.append(manager.catalogPreparationWitness.health[original.document.workspaceID])
                }
                defer { observation.cancel() }
                gate.release()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.publicationSequence, latest.publicationSequence)
                XCTAssertEqual(events.catalogCheckpoints.map(\.publicationSequence), [latest.publicationSequence], "an older writable catalog must not be accepted after a newer degraded point observation")
                XCTAssertEqual(acceptedHealth, [degraded.health])
                XCTAssertEqual(preparations, 2, "a health-only authority transition uses the existing single refetch")
                XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], degraded.health)
            }
        }

        func testCatalogAttemptFencesHealthObservedAfterReadForFullAndMetadataApplications() async throws {
            for metadataOnly in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let initial = await f.runtime.workspaceStore.snapshot()
                    let models = try f.decoded(initial)
                    let baseline = try XCTUnwrap(manager.applyDomainWorkspaceCatalog(
                        initial, projection: .full(models), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let original = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    let originalBytes = try Data(contentsOf: original.document.fileURL)
                    // This is the snapshot-return/preparation window from the review: the attempt
                    // predates the read, but the point observation precedes any decode witness.
                    let attempt = manager.beginDomainCatalogAttempt()
                    let stale = await f.runtime.workspaceStore.snapshot()
                    try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let latest = await f.runtime.workspaceStore.snapshot()
                    let degraded = try XCTUnwrap(latest.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                    XCTAssertEqual(degraded.revisions, original.revisions)
                    XCTAssertEqual(degraded.document.contentDigest, original.document.contentDigest)
                    XCTAssertEqual(latest.catalogRevision, initial.catalogRevision)
                    XCTAssertGreaterThan(latest.publicationSequence, stale.publicationSequence)
                    manager.applyDomainAuthorityBaseline(
                        workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                        digest: degraded.document.contentDigest, health: degraded.health,
                        catalogRevision: latest.catalogRevision
                    )
                    let projection: DomainCatalogProjection = metadataOnly
                        ? .metadata(baselineGeneration: baseline.reconciliationGeneration) : .full(models)
                    let before = manager.workspaceChooserPresentation
                    XCTAssertEqual(manager.catalogReadRejection(stale, attempt: attempt), .superseded)
                    let rejected = manager.applyDomainWorkspaceCatalog(
                        stale, projection: projection, preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata, attempt: attempt
                    )
                    XCTAssertEqual(rejected.rejection, .superseded)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.reconciliationGeneration)
                    XCTAssertEqual(manager.workspaceChooserPresentation, before)
                    XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], degraded.health)

                    // A later read may legitimately recover health without changing any document
                    // revision. Do not make disagreement with the existing baseline a permanent fence.
                    let recoveryAttempt = manager.beginDomainCatalogAttempt()
                    try originalBytes.write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let recovered = await f.runtime.workspaceStore.snapshot()
                    let healthy = try XCTUnwrap(recovered.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(healthy.health, .writable)
                    XCTAssertEqual(healthy.revisions, original.revisions)
                    XCTAssertEqual(recovered.catalogRevision, initial.catalogRevision)
                    let accepted = manager.applyDomainWorkspaceCatalog(
                        recovered, projection: projection, preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata, attempt: recoveryAttempt
                    )
                    XCTAssertEqual(accepted.receipt?.kind, metadataOnly ? .metadata : .full)
                    XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], .writable)
                }
            }
        }

        func testCatalogAttemptRejectsIntermediateHealthAfterSameValuePointObservation() async throws {
            for observesIntermediateHealth in [false, true] {
                try await Fixture.run { f in
                    let manager = f.makeManager()
                    let initial = await f.runtime.workspaceStore.snapshot()
                    let baseline = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        initial, projection: .full(f.decoded(initial)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let original = try XCTUnwrap(initial.workspaces.first { $0.document.workspaceID == Fixture.aardvarkID })
                    let originalBytes = try Data(contentsOf: original.document.fileURL)
                    let attempt = manager.beginDomainCatalogAttempt()
                    try Data("malformed externally edited workspace".utf8).write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let stale = await f.runtime.workspaceStore.snapshot()
                    let degraded = try XCTUnwrap(stale.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(degraded.health, .degradedReadOnly(reason: "external_workspace_decode_failed"))
                    if observesIntermediateHealth {
                        manager.applyDomainAuthorityBaseline(
                            workspaceID: degraded.document.workspaceID, revisions: degraded.revisions,
                            digest: degraded.document.contentDigest, health: degraded.health,
                            catalogRevision: stale.catalogRevision
                        )
                    }
                    try originalBytes.write(to: original.document.fileURL, options: .atomic)
                    _ = await f.runtime.workspaceStore.reloadExternalChanges()
                    let recovered = await f.runtime.workspaceStore.snapshot()
                    let healthy = try XCTUnwrap(recovered.workspaces.first { $0.document.workspaceID == original.document.workspaceID })
                    XCTAssertEqual(healthy.health, original.health)
                    XCTAssertEqual(healthy.revisions, degraded.revisions)
                    XCTAssertEqual(recovered.catalogRevision, stale.catalogRevision)
                    XCTAssertGreaterThan(recovered.publicationSequence, stale.publicationSequence)
                    // Without the intermediate point read this equals the manager's existing value.
                    // It is still newer evidence than the suspended degraded snapshot.
                    manager.applyDomainAuthorityBaseline(
                        workspaceID: healthy.document.workspaceID, revisions: healthy.revisions,
                        digest: healthy.document.contentDigest, health: healthy.health,
                        catalogRevision: recovered.catalogRevision
                    )
                    let rejected = manager.applyDomainWorkspaceCatalog(
                        stale, projection: .metadata(baselineGeneration: baseline.reconciliationGeneration),
                        preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata, attempt: attempt
                    )
                    XCTAssertEqual(rejected.rejection, .superseded)
                    XCTAssertEqual(manager.domainCatalogReconciliationGeneration, baseline.reconciliationGeneration)
                    XCTAssertEqual(manager.catalogPreparationWitness.health[original.document.workspaceID], .writable)
                }
            }
        }

        func testCoveringManagerReconciliationDuringPreparationCreditsBridgeWithoutReadoptingModels() async throws {
            for coveringPreparation in [1, 2] {
                try await Fixture.run { f in
                    let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                    let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let gate = f.makeGate()
                    let entered = Signal("initial preparation ready before manager reconciliation")
                    var preparations = 0
                    bridge.catalogPreparationDidFinishForTesting = { _ in
                        preparations += 1
                        if preparations < coveringPreparation {
                            // Local edits no longer discard immutable canonical decodes. Exercise
                            // the final refetch using a real competing resolved catalog attempt.
                            manager.markWorkspaceDirty(workspaceID: Fixture.aardvarkID)
                            let catalog = await f.runtime.workspaceStore.snapshot()
                            XCTAssertTrue(manager.reportDomainCatalogFailure(
                                .modelProjection("competing attempt before handoff"), snapshot: catalog,
                                attempt: manager.beginDomainCatalogAttempt()
                            ))
                            return
                        }
                        entered.fire()
                        await gate.wait()
                    }
                    window.restartDomainWorkspaceProjectionForTesting()
                    try await f.wait(entered)
                    let catalog = await f.runtime.workspaceStore.snapshot()
                    let receipt = try XCTUnwrap(try manager.applyDomainWorkspaceCatalog(
                        catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                        rootMapPolicy: .snapshotMetadata
                    ).receipt)
                    let workspace = try XCTUnwrap(manager.workspace(withID: Fixture.aardvarkID))
                    let tab = try XCTUnwrap(workspace.composeTabs.first)
                    let title = "Local descendant of the covering reconciliation"
                    manager.updateComposeTabPresentation(workspaceID: workspace.id, tabIDs: [tab.id]) { _, value in
                        value.name = title
                    }
                    manager.markWorkspaceDirty(workspaceID: workspace.id)
                    let adoptions = catalog.workspaces.map {
                        manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                    }
                    gate.release()
                    let accepted = try await f.awaitCatalogProjection(window)
                    XCTAssertEqual(preparations, coveringPreparation, "handoff must not trigger a third decode")
                    XCTAssertEqual(receipt.kind, .full)
                    XCTAssertEqual(accepted.catalogReceipt?.kind, .metadata)
                    XCTAssertEqual(catalog.workspaces.map {
                        manager.adoptedFullDocumentGeneration(workspaceID: $0.document.workspaceID, contentDigest: $0.document.contentDigest)
                    }, adoptions, "the bridge must not replace already-qualified document lineages")
                    XCTAssertEqual(manager.workspace(withID: workspace.id)?.composeTabs.first?.name, title)
                    XCTAssertNil(manager.workspaceChooserPresentation.failure)
                }
            }
        }

        func testFinalPreparationHandoffPreservesNewerCatalogFailure() async throws {
            try await Fixture.run { f in
                let (window, manager, _, _) = await f.makeWindowWithHeldInitialProjection()
                let bridge = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let gate = f.makeGate()
                let entered = Signal("final preparation ready before covering reconciliation")
                var preparations = 0
                bridge.catalogPreparationDidFinishForTesting = { _ in
                    preparations += 1
                    if preparations == 1 {
                        // Force authority-attempt supersession, not the redundant local-edit
                        // decode retry removed by canonical preparation reuse.
                        manager.markWorkspaceDirty(workspaceID: Fixture.aardvarkID)
                        let catalog = await f.runtime.workspaceStore.snapshot()
                        XCTAssertTrue(manager.reportDomainCatalogFailure(
                            .modelProjection("competing attempt before final preparation"), snapshot: catalog,
                            attempt: manager.beginDomainCatalogAttempt()
                        ))
                        return
                    }
                    entered.fire()
                    await gate.wait()
                }
                window.restartDomainWorkspaceProjectionForTesting()
                try await f.wait(entered)
                let catalog = await f.runtime.workspaceStore.snapshot()
                XCTAssertNotNil(try manager.applyDomainWorkspaceCatalog(
                    catalog, projection: .full(f.decoded(catalog)), preferredActiveWorkspaceID: nil,
                    rootMapPolicy: .snapshotMetadata
                ).receipt)
                XCTAssertTrue(manager.reportDomainCatalogFailure(
                    .modelProjection("newer independent failure"), snapshot: catalog,
                    attempt: manager.beginDomainCatalogAttempt()
                ))
                let failure = manager.workspaceChooserPresentation.failure
                let issue = manager.domainWorkspaceAuthorityIssue
                gate.release()
                let accepted = try await f.awaitCatalogProjection(window)
                XCTAssertEqual(accepted.catalogReceipt?.kind, .metadata)
                XCTAssertEqual(preparations, 2)
                XCTAssertNotNil(failure)
                XCTAssertEqual(manager.workspaceChooserPresentation.failure, failure)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue, issue)
            }
        }
    }

    extension NewWindowInitialSelectionTests {
        struct InjectedDecodeFailure: LocalizedError {
            static let diagnostic = "injected catalog record decode failure"
            var errorDescription: String? {
                Self.diagnostic
            }
        }

        // MARK: - Fixture

        @MainActor
        final class Signal {
            let expectation: XCTestExpectation
            private(set) var count = 0

            init(_ description: String) {
                expectation = XCTestExpectation(description: description)
            }

            func fire() {
                count += 1
                if count == 1 { expectation.fulfill() }
            }
        }

        @MainActor
        final class Gate {
            private var opened = false
            private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

            func wait(onWaiting: (() -> Void)? = nil) async {
                guard !opened else { return }
                let id = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation {
                        guard !opened, !Task.isCancelled else {
                            $0.resume()
                            return
                        }
                        waiters[id] = $0
                        onWaiting?()
                    }
                } onCancel: {
                    Task { @MainActor in
                        self.waiters.removeValue(forKey: id)?.resume()
                    }
                }
            }

            func release() {
                opened = true
                let pending = waiters
                waiters.removeAll()
                pending.values.forEach { $0.resume() }
            }
        }

        /// Sendable, instance-owned adaptation of Gate for the runtime's non-MainActor bootstrap hook.
        actor BootstrapGate {
            private var opened = false
            private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
            private(set) var entries = 0
            private(set) var wasCancelled = false

            func wait(onWaiting: @Sendable () -> Void) async {
                entries += 1
                guard !opened else { return }
                let id = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation {
                        guard !opened, !Task.isCancelled else {
                            $0.resume()
                            return
                        }
                        waiters[id] = $0
                        onWaiting()
                    }
                } onCancel: {
                    Task { await self.cancel(id) }
                }
                wasCancelled = Task.isCancelled
            }

            private func cancel(_ id: UUID) {
                waiters.removeValue(forKey: id)?.resume()
            }

            func release() {
                opened = true
                let pending = waiters
                waiters.removeAll()
                pending.values.forEach { $0.resume() }
            }
        }

        @MainActor
        struct Hold {
            let gate: Gate
            let entered: Signal
        }

        @MainActor
        final class Counter {
            private(set) var count = 0
            func increment() {
                count += 1
            }
        }

        /// Records publisher arguments (never getter snapshots inside willSet callbacks).
        /// Records every bridge observation event; resolves when an attempt through a sequence was
        /// either accepted (checkpoint) or rejected, so absence of a checkpoint is never inferred by time.
        @MainActor
        final class ProjectionEventRecorder {
            private(set) var events: [DomainWorkspacePresentationBridge.ProjectionObservationEvent] = []
            private var token: AnyCancellable?
            private var pending: (sequence: UInt64, signal: Signal)?

            init(bridge: DomainWorkspacePresentationBridge) {
                token = bridge.projectionObservationPublisherForTesting.sink { [weak self] event in
                    guard let self else { return }
                    events.append(event)
                    if let pending, Self.resolves(event, through: pending.sequence) { pending.signal.fire() }
                }
            }

            var catalogCheckpoints: [DomainWorkspacePresentationBridge.ProjectionCheckpoint] {
                events.compactMap { if case let .applied(checkpoint) = $0, checkpoint.catalogReceipt != nil { checkpoint } else { nil } }
            }

            func resolution(through sequence: UInt64) -> Signal {
                let signal = Signal("bridge resolved publication \(sequence)")
                if events.contains(where: { Self.resolves($0, through: sequence) }) { signal.fire() }
                pending = (sequence, signal)
                return signal
            }

            func detach() {
                token?.cancel()
                token = nil
            }

            private static func resolves(
                _ event: DomainWorkspacePresentationBridge.ProjectionObservationEvent, through sequence: UInt64
            ) -> Bool {
                switch event {
                case let .applied(checkpoint): checkpoint.publicationSequence >= sequence
                case let .rejected(_, rejectedSequence, _): rejectedSequence >= sequence
                case .stopped: false
                }
            }
        }

        @MainActor
        final class SelectionRecorder {
            private(set) var emittedIDs: [UUID?] = []
            private(set) var routes: [AppRootRoute] = []
            private(set) var consumedIDs: [UUID?] = []
            private var consumptionWaiters: [(target: Int, signal: Signal)] = []
            private var cancellables: Set<AnyCancellable> = []
            private weak var observedRoute: ContentViewModel?

            init(manager: WorkspaceManagerViewModel, route: ContentViewModel?) {
                manager.events.activeWorkspaceIDChanges
                    .sink { [weak self] in self?.emittedIDs.append($0) }
                    .store(in: &cancellables)
                guard let route else { return }
                observedRoute = route
                route.setRootRouteChangeHandlerForTesting { [weak self] in self?.routes.append($0) }
                route.setWorkspaceRouteConsumptionHandlerForTesting { [weak self] id in
                    guard let self else { return }
                    XCTAssertLessThan(consumedIDs.count, emittedIDs.count, "Route consumed without a matching active-ID emission")
                    consumedIDs.append(id)
                    let consumedCount = consumedIDs.count
                    let ready = consumptionWaiters.filter { consumedCount >= $0.target }
                    consumptionWaiters.removeAll { consumedCount >= $0.target }
                    ready.forEach { $0.signal.fire() }
                }
            }

            func signalWhenConsumed(through target: Int) -> Signal? {
                guard consumedIDs.count < target else { return nil }
                let signal = Signal("route consumed active-ID emissions through count \(target)")
                consumptionWaiters.append((target, signal))
                return signal
            }

            func detach() {
                observedRoute?.setRootRouteChangeHandlerForTesting(nil)
                observedRoute = nil
                cancellables.removeAll()
                consumptionWaiters.removeAll()
            }
        }

        @MainActor
        final class ChooserRecorder {
            let manager: WorkspaceManagerViewModel
            private(set) var emitted: [WorkspaceChooserPresentation] = []
            private(set) var consumed: [WorkspaceChooserConsumption] = []
            private var token: AnyCancellable?

            init(manager: WorkspaceManagerViewModel) {
                self.manager = manager
                token = manager.events.workspaceChooserPresentationChanges.sink { [weak self] value in
                    self?.emitted.append(value)
                }
                manager.setWorkspaceChooserConsumptionHandlerForTesting { [weak self] value in
                    self?.consumed.append(value)
                }
            }

            func consume(_ query: WorkspaceChooserQuery) throws -> WorkspaceChooserConsumption {
                let start = consumed.count
                _ = WorkspaceChooserResultsView(workspaceManager: manager, query: query, onOpenWorkspace: { _ in }).body
                XCTAssertGreaterThan(consumed.count, start, "The real results body must emit its branch inputs")
                return try XCTUnwrap(consumed.last)
            }

            func detach() {
                manager.setWorkspaceChooserConsumptionHandlerForTesting(nil)
                token?.cancel()
                token = nil
            }
        }

        @MainActor
        final class NewWindowInitialSelectionFixture {
            enum Failure: Error {
                case timedOut(String)
                case isolation(String)
                case seedMismatch(String)
            }

            static let defaultID = UUID(uuidString: "D0000000-0000-0000-0000-000000000001")!
            static let aardvarkID = UUID(uuidString: "A0000000-0000-0000-0000-000000000002")!
            static let requestedID = UUID(uuidString: "E0000000-0000-0000-0000-000000000003")!
            static let namesakeID = UUID(uuidString: "B0000000-0000-0000-0000-000000000004")!
            private static let fixedDate = Date(timeIntervalSince1970: 1_780_000_000)

            static func model(id: UUID, name: String, isSystem: Bool = false) -> WorkspaceModel {
                let tabID = UUID(uuidString: "7AB00000-0000-0000-0000-" + String(id.uuidString.suffix(12)))!
                return WorkspaceModel(
                    id: id,
                    dateModified: fixedDate,
                    name: name,
                    repoPaths: [],
                    lastUsed: fixedDate,
                    isSystemWorkspace: isSystem,
                    composeTabs: [ComposeTabState(id: tabID, name: "Fixture")],
                    activeComposeTabID: tabID
                )
            }

            static var standardSeeds: [WorkspaceModel] {
                [
                    model(id: defaultID, name: "Default", isSystem: true),
                    model(id: aardvarkID, name: "Aardvark"),
                    model(id: requestedID, name: "Z requested")
                ]
            }

            static var standardIDs: Set<UUID> {
                Set(standardSeeds.map(\.id))
            }

            static var defaultFirstSeeds: [WorkspaceModel] {
                [
                    model(id: defaultID, name: "Default", isSystem: true),
                    model(id: aardvarkID, name: "Mango"),
                    model(id: requestedID, name: "Z requested")
                ]
            }

            static let earlierSystemID = UUID(uuidString: "5B000000-0000-0000-0000-000000000006")!

            /// A second System sorting before Default makes startup recovery target a different ID.
            static var twoSystemSeeds: [WorkspaceModel] {
                standardSeeds + [model(id: earlierSystemID, name: "Aaa System", isSystem: true)]
            }

            static var userOnlySeeds: [WorkspaceModel] {
                [model(id: aardvarkID, name: "Aardvark"), model(id: requestedID, name: "Z requested")]
            }

            static var namesakeSeeds: [WorkspaceModel] {
                [model(id: aardvarkID, name: "Aardvark"), model(id: namesakeID, name: "Default"), model(id: requestedID, name: "Z requested")]
            }

            let base: URL
            let storage: URL
            private let seeds: [WorkspaceModel]
            /// Indexed seeds written without a document: the runtime imports them as unavailable members.
            private let unavailableSeedIDs: Set<UUID>
            private(set) var runtime: MCPDomainRuntime!
            private let polling = CodexModelPollingService(client: EmptyModelClient())
            private var windows: [WindowState] = []
            private var projectionObserversByWindowID: [Int: DomainWorkspaceProjectionObserver] = [:]
            private var tornDownWindowIDs: Set<Int> = []
            private var routes: [ContentViewModel] = []
            private var recorders: [SelectionRecorder] = []
            private var chooserRecorders: [ChooserRecorder] = []
            private var projectionEventRecorders: [ProjectionEventRecorder] = []
            private var managers: [WorkspaceManagerViewModel] = []
            private var gates: [Gate] = []
            private var ownedJoins: [() async -> Void] = []
            private var cleanupHostIDs: Set<ObjectIdentifier> = []
            private var canRemoveStorage = true
            private var bootstrapGate: BootstrapGate?
            private var runtimeStartTask: Task<Void, Error>?
            private var previousStoragePreference: Any?
            private var previousOnboardingPreference: Any?
            private var changedDefaults = false
            private var networkWasRunning = true
            private var publicationSequence: UInt64 = 0
            private var didShutdown = false

            private init(sandbox: URL, seeds: [WorkspaceModel], unavailableSeedIDs: Set<UUID>) {
                base = sandbox.appendingPathComponent("new-window-selection-\(UUID().uuidString)", isDirectory: true)
                storage = AppProfileLocations.current.customWorkspaceDirectory(
                    selectedDirectory: base.appendingPathComponent("Workspaces", isDirectory: true)
                )
                self.seeds = seeds
                self.unavailableSeedIDs = unavailableSeedIDs
            }

            static func run(
                seeds: [WorkspaceModel]? = nil,
                unavailableSeedIDs: Set<UUID> = [],
                deferredStart: Bool = false,
                beforeRuntimeStart: ((NewWindowInitialSelectionFixture) throws -> Void)? = nil,
                _ body: (NewWindowInitialSelectionFixture) async throws -> Void
            ) async throws {
                // Must precede settings, singleton, sidecar, key, and store access.
                let sandbox = try WorkspaceTestProcessSandbox.validate()
                let fixture = NewWindowInitialSelectionFixture(
                    sandbox: sandbox, seeds: seeds ?? standardSeeds, unavailableSeedIDs: unavailableSeedIDs
                )
                do {
                    try await fixture.setUp(sandbox: sandbox, deferredStart: deferredStart, beforeRuntimeStart: beforeRuntimeStart)
                    try await body(fixture)
                    await fixture.shutdown()
                } catch {
                    await fixture.shutdown()
                    throw error
                }
            }

            private func setUp(
                sandbox: URL, deferredStart: Bool,
                beforeRuntimeStart: ((NewWindowInitialSelectionFixture) throws -> Void)?
            ) async throws {
                guard !GlobalSettingsStore.shared.mcpAutoStart() else { throw Failure.isolation("MCP auto-start enabled") }
                guard AppLaunchConfiguration.current.forcedRootRoute == nil,
                      !AppLaunchConfiguration.current.forcesMCPAutoStart
                else { throw Failure.isolation("forced launch configuration") }
                let agentStorage = await AgentSessionDataService.shared.test_workspaceRootURL().resolvingSymlinksInPath()
                let chatStorage = ChatDataService.test_workspaceRootURL().resolvingSymlinksInPath()
                guard agentStorage.path.hasPrefix(sandbox.path + "/"), chatStorage.path.hasPrefix(sandbox.path + "/") else {
                    throw Failure.isolation("sidecar storage outside sandbox")
                }
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                previousStoragePreference = UserDefaults.standard.object(forKey: "GlobalCustomStorageURL")
                previousOnboardingPreference = UserDefaults.standard.object(forKey: "agentOnboardingHasSeen")
                changedDefaults = true
                UserDefaults.standard.set(storage.path, forKey: "GlobalCustomStorageURL")
                // Keep route evaluation off the process-wide onboarding presentation slot.
                UserDefaults.standard.set(true, forKey: "agentOnboardingHasSeen")
                networkWasRunning = await ServerNetworkManager.shared.isRunning()

                for seed in seeds where !unavailableSeedIDs.contains(seed.id) {
                    let url = workspaceURL(for: seed)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try JSONEncoder().encode(seed).write(to: url, options: .atomic)
                }
                try JSONEncoder().encode(seeds.map {
                    WorkspaceIndexEntry(
                        id: $0.id, name: $0.name, customStoragePath: nil,
                        isSystemWorkspace: $0.isSystemWorkspace, isHiddenInMenus: $0.isHiddenInMenus
                    )
                }).write(to: indexURL, options: .atomic)

                try beforeRuntimeStart?(self)
                runtime = MCPDomainRuntime(configuration: .init(
                    mode: .app, profileIdentifier: "issue1128-\(UUID().uuidString)",
                    storageDirectory: base.appendingPathComponent("runtime"), workspaceStorageDirectory: storage,
                    eventDirectory: base.appendingPathComponent("events"), temporaryDirectory: base.appendingPathComponent("tmp"),
                    externalReloadInterval: nil
                ))
                if !deferredStart {
                    startRuntime()
                    try await joinRuntimeStartAndValidateSeeds()
                }
            }

            func holdColdBootstrap() async -> (gate: BootstrapGate, entered: XCTestExpectation) {
                precondition(runtimeStartTask == nil)
                let gate = BootstrapGate()
                let entered = XCTestExpectation(description: "shared bootstrap entered before persistence")
                bootstrapGate = gate
                await runtime.workspaceStore.testSetBeforeBootstrapPersistence {
                    await gate.wait { entered.fulfill() }
                }
                return (gate, entered)
            }

            func startRuntime() {
                precondition(runtimeStartTask == nil)
                let runtime = runtime!
                runtimeStartTask = Task { try await runtime.start() }
            }

            func cancelRuntimeStart() {
                runtimeStartTask?.cancel()
            }

            func joinRuntimeStartAndValidateSeeds() async throws {
                try await runtimeStartTask?.value
                // Verify canonical import only after the held bootstrap gate has been released.
                // A snapshot also joins shared bootstrap if the outer runtime-start task was cancelled.
                try await validateBootstrapSeeds()
            }

            private func validateBootstrapSeeds() async throws {
                // Verify the actual canonical import before any Window exists in warm fixtures; otherwise the initial
                // bridge path could exit and turn the regression into a timeout.
                let snapshot = await runtime.workspaceStore.snapshot()
                guard snapshot.isBootstrapped else { throw Failure.seedMismatch("runtime not bootstrapped") }
                let imported = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0) })
                let available = seeds.filter { !unavailableSeedIDs.contains($0.id) }
                guard imported.count == available.count else { throw Failure.seedMismatch("imported \(imported.count) of \(available.count)") }
                for seed in available {
                    guard let record = imported[seed.id],
                          record.document.metadata.isSystemWorkspace == seed.isSystemWorkspace,
                          record.revisions.dirtyRevision == nil
                    else { throw Failure.seedMismatch(seed.name) }
                }
                if available.contains(where: { $0.id == Self.aardvarkID }), available.contains(where: { $0.id == Self.defaultID }) {
                    let order = snapshot.workspaces.map(\.document.workspaceID)
                    let expectsAardvarkFirst = seeds.first { $0.id == Self.aardvarkID }?.name == "Aardvark"
                    guard (order.firstIndex(of: Self.aardvarkID)! < order.firstIndex(of: Self.defaultID)!) == expectsAardvarkFirst else {
                        throw Failure.seedMismatch("unexpected runtime catalog order")
                    }
                }
            }

            /// Restore only this fixture's stale migration index/document after a real tombstoned delete.
            func deleteAndRestoreLegacyGhost(_ ghost: WorkspaceModel) async throws {
                let indexBytes = try Data(contentsOf: indexURL)
                let documentURL = workspaceURL(for: ghost)
                let documentBytes = try Data(contentsOf: documentURL)
                XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: documentBytes).id, ghost.id)
                let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -11421)
                let catalog = await client.snapshot()
                let record = await client.canonicalWorkspaceSnapshot(ghost.id)
                let canonical = try XCTUnwrap(record)
                let outcome = await client.delete(
                    workspaceID: ghost.id, expectedCatalogRevision: catalog.catalogRevision,
                    expectedWorkspaceRevision: canonical.revisions.workingRevision
                )
                XCTAssertEqual(outcome.disposition, .applied)
                let deleted = await client.snapshot()
                XCTAssertFalse(deleted.workspaces.contains { $0.document.workspaceID == ghost.id })
                XCTAssertFalse(deleted.unavailableWorkspaceIDs.contains(ghost.id))
                let missing = await client.canonicalWorkspaceSnapshot(ghost.id)
                XCTAssertNil(missing)
                try FileManager.default.createDirectory(at: documentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try documentBytes.write(to: documentURL, options: .atomic)
                try indexBytes.write(to: indexURL, options: .atomic)
                XCTAssertTrue(try legacyIDs().contains(ghost.id))
            }

            func legacyIDs() throws -> Set<UUID> {
                try Set(JSONDecoder().decode([WorkspaceIndexEntry].self, from: Data(contentsOf: indexURL)).map(\.id))
            }

            private var indexURL: URL {
                storage.appendingPathComponent("workspacesIndex.json")
            }

            func workspaceURL(for workspace: WorkspaceModel) -> URL {
                storage.appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id))
                    .appendingPathComponent("workspace.json")
            }

            // MARK: Construction

            func makeWindow(intent: MainWindowOpenIntent, registry: WindowStatesManager) -> WindowState {
                let window = WindowState(openIntentOverride: intent, windowStatesManager: registry, domainRuntime: runtime)
                windows.append(window)
                return window
            }

            /// Production composition with its sole bridge; no NSWindow, registration, or server.
            func makeWindow(configureOracle: (@MainActor (OracleViewModel) -> Void)? = nil) -> WindowState {
                let window = WindowState(
                    contextBuilderProviderFactory: { _, _, _, _ in
                        UnsupportedHeadlessAgentProvider(reason: "NewWindowInitialSelection fixture never streams")
                    },
                    domainRuntime: runtime,
                    keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
                    codexModelPollingService: polling,
                    loadStoredAPISettingsDataOnInit: false
                )
                configureOracle?(window.oracleViewModel)
                guard let bridge = window.domainWorkspacePresentationBridgeForTesting else {
                    preconditionFailure("Window fixture requires a domain workspace presentation bridge")
                }
                projectionObserversByWindowID[window.windowID] = DomainWorkspaceProjectionObserver(bridge: bridge)
                windows.append(window)
                return window
            }

            func projectionObserver(for window: WindowState) -> DomainWorkspaceProjectionObserver {
                guard let observer = projectionObserversByWindowID[window.windowID] else {
                    preconditionFailure("Window fixture is missing its projection observer")
                }
                return observer
            }

            func projectionState(
                for window: WindowState
            ) -> DomainWorkspacePresentationBridge.ProjectionObservationState {
                guard let bridge = window.domainWorkspacePresentationBridgeForTesting else {
                    preconditionFailure("Window fixture is missing its projection bridge")
                }
                return bridge.projectionObservationStateForTesting
            }

            /// Constructs the route and installs its sole recorder synchronously, before any test yield
            /// can let the route's initial RunLoop.main delivery run.
            func makeRecordedRoute(for window: WindowState) -> (route: ContentViewModel, recorder: SelectionRecorder) {
                let route = ContentViewModel(state: window)
                let recorder = SelectionRecorder(manager: window.workspaceManager, route: route)
                routes.append(route)
                recorders.append(recorder)
                return (route, recorder)
            }

            /// Real Window with its sole Bridge stopped/joined, so DEBUG seams are installed
            /// before the restarted Bridge's first projection.
            func makeWindowWithHeldInitialProjection(configureOracle: (@MainActor (OracleViewModel) -> Void)? = nil) async -> (
                WindowState, WorkspaceManagerViewModel, ChooserRecorder, ProjectionEventRecorder
            ) {
                let window = makeWindow(configureOracle: configureOracle)
                let chooser = makeChooserRecorder(manager: window.workspaceManager)
                await window.joinDomainWorkspaceBridgeForTesting()
                return (window, window.workspaceManager, chooser, recordProjectionEvents(window))
            }

            /// Re-lays out the SAME offscreen hosts until `done` (bounded; drains the run loop, no sleeps).
            func relayout(_ hosts: [NSView], until done: () -> Bool) async throws {
                for _ in 0 ..< 20 {
                    for host in hosts {
                        host.needsLayout = true
                        host.layoutSubtreeIfNeeded()
                    }
                    if done() { return }
                    let drain = Signal("offscreen chooser run-loop drain")
                    RunLoop.main.schedule { drain.fire() }
                    try await wait(drain)
                }
            }

            /// Repairs an unavailable seed by writing its document bytes into isolated storage.
            func writeSeedDocument(_ id: UUID) throws {
                try writeDocument(XCTUnwrap(seeds.first { $0.id == id }))
            }

            func writeDocument(_ workspace: WorkspaceModel) throws {
                let url = workspaceURL(for: workspace)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(workspace).write(to: url, options: .atomic)
            }

            /// Writes the isolated legacy index; nil writes malformed bytes (aggregate degradation).
            func writeLegacyIndex(_ workspaces: [WorkspaceModel]?) throws {
                let bytes = try workspaces.map { workspaces in
                    try JSONEncoder().encode(workspaces.map {
                        WorkspaceIndexEntry(
                            id: $0.id, name: $0.name, customStoragePath: nil,
                            isSystemWorkspace: $0.isSystemWorkspace, isHiddenInMenus: $0.isHiddenInMenus
                        )
                    })
                } ?? Data("not-a-workspace-index".utf8)
                try bytes.write(to: indexURL, options: .atomic)
            }

            func awaitCatalogRefresh(_ window: WindowState) async {
                await window.domainWorkspacePresentationBridgeForTesting?.awaitCatalogRefreshForTesting()
            }

            func makeChooserRecorder(manager: WorkspaceManagerViewModel) -> ChooserRecorder {
                let recorder = ChooserRecorder(manager: manager)
                chooserRecorders.append(recorder)
                return recorder
            }

            func makeRecorder(manager: WorkspaceManagerViewModel) -> SelectionRecorder {
                let recorder = SelectionRecorder(manager: manager, route: nil)
                recorders.append(recorder)
                return recorder
            }

            /// Manager-level fixture with startup disabled and no competing live bridge.
            func makeManager(
                withAuthority: Bool = true,
                coordinator: WorkspaceActivityCoordinator? = nil
            ) -> WorkspaceManagerViewModel {
                let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
                let files = WorkspaceFilesViewModel()
                let api = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
                let windowID = -1128 - managers.count
                let prompt = PromptViewModel(
                    fileManager: files, apiSettingsViewModel: api, windowID: windowID,
                    settingsManager: WindowSettingsManager(windowID: windowID)
                )
                let manager = WorkspaceManagerViewModel(
                    fileManager: files,
                    promptViewModel: prompt,
                    domainWorkspaceAuthorityClient: withAuthority
                        ? DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: windowID)
                        : nil,
                    workspaceActivityCoordinator: coordinator ?? WorkspaceActivityCoordinator(),
                    performInitialWorkspaceActivation: false
                )
                managers.append(manager)
                return manager
            }

            func makeGate() -> Gate {
                let gate = Gate()
                gates.append(gate)
                return gate
            }

            /// The windows and session writers borrow the selected runtime. Join them
            /// on both exits before the composition restores its normal registry.
            func withScopedRuntime(_ body: () async throws -> Void) async throws {
                try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                    do {
                        try await body()
                    } catch {
                        await shutdown()
                        throw error
                    }
                    await shutdown()
                }
            }

            func ownSavedHostForCleanup(_ host: AgentSessionRuntimeHost, sessionID: UUID) {
                // Ending a preparation schedules cleanup but does not await the writer.
                joinHostForCleanup(host) {
                    WindowStatesManager.shared.sessionLinkHost.startSavedHostRetirement(host, sessionID: sessionID, destructive: false)
                }
            }

            func ownAgentHostForCleanup(_ host: AgentSessionRuntimeHost) {
                joinHostForCleanup(host) { host.beginAuthorizedRetirement() }
            }

            private func joinHostForCleanup(_ host: AgentSessionRuntimeHost, start: @escaping @MainActor () -> AgentSessionHostDrainRuntime) {
                guard cleanupHostIDs.insert(ObjectIdentifier(host)).inserted else { return }
                ownedJoins.append { [weak self] in
                    // Resource cleanup can outlive the writer claim. Join an existing drain first.
                    guard host.scope.retainedDrain != nil || !host.scope.hasReleasedWriterClaims else { return }
                    let drain = host.scope.retainedDrain ?? start()
                    let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    if result != .released { self?.canRemoveStorage = false }
                    XCTAssertEqual(result, .released)
                }
            }

            func startOwned<Value>(_ operation: @escaping @MainActor () async -> Value) -> Task<Value, Never> {
                let task = Task { await operation() }
                ownedJoins.append { _ = await task.value }
                return task
            }

            func markTornDown(_ window: WindowState) {
                tornDownWindowIDs.insert(window.windowID)
            }

            // MARK: Hooks

            func holdPublication(_ manager: WorkspaceManagerViewModel, of workspaceID: UUID) -> Hold {
                let hold = Hold(gate: makeGate(), entered: Signal("switch reached publication"))
                manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
                    guard id == workspaceID, hold.entered.count == 0 else { return }
                    hold.entered.fire()
                    await hold.gate.wait()
                }
                return hold
            }

            func holdHydrationSpawn(_ manager: WorkspaceManagerViewModel, of workspaceID: UUID) -> Hold {
                let hold = Hold(gate: makeGate(), entered: Signal("published switch reached hydration spawn"))
                manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
                    guard id == workspaceID, hold.entered.count == 0 else { return }
                    hold.entered.fire()
                    await hold.gate.wait()
                }
                return hold
            }

            func countRecoveryBegins(_ manager: WorkspaceManagerViewModel) -> Counter {
                let counter = Counter()
                manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting { counter.increment() }
                return counter
            }

            // MARK: Observation

            /// A deadline detects failed progress; it never establishes ordering.
            func wait(_ signal: Signal, timeout: TimeInterval = 15) async throws {
                guard await XCTWaiter.fulfillment(of: [signal.expectation], timeout: timeout) == .completed else {
                    releaseAllGates()
                    throw Failure.timedOut(signal.expectation.expectationDescription)
                }
            }

            /// Acknowledges that a bridge waiter is registered (bounded; no sleeps).
            func awaitPendingProjectionWaiter(_ observer: DomainWorkspaceProjectionObserver) async throws {
                for _ in 0 ..< 10000 {
                    if observer.pendingWaiterCount > 0 { return }
                    await Task.yield()
                }
                releaseAllGates()
                throw Failure.timedOut("projection waiter registration")
            }

            /// Requires an accepted catalog THROUGH the current authority sequence. Receipt/completeness
            /// assertions must use this, never a silently older receipt beneath a later self echo.
            @discardableResult
            func awaitCatalogProjection(
                _ window: WindowState
            ) async throws -> DomainWorkspacePresentationBridge.ProjectionCheckpoint {
                let catalog = await runtime.workspaceStore.snapshot()
                guard let accepted = await projectionObserver(for: window).waitForProjection(
                    afterGeneration: 0, through: catalog.publicationSequence,
                    requireCatalogApplication: true, timeout: .seconds(15)
                ) else {
                    releaseAllGates()
                    throw Failure.timedOut("bridge catalog projection through \(catalog.publicationSequence)")
                }
                return accepted
            }

            /// Route/lifecycle journeys need current catch-up over an existing accepted baseline, not a
            /// new catalog receipt for a valid self echo. Returns the actual current checkpoint, not the baseline.
            @discardableResult
            func awaitCaughtUpWithCatalogBaseline(
                _ window: WindowState
            ) async throws -> DomainWorkspacePresentationBridge.ProjectionCheckpoint {
                let catalog = await runtime.workspaceStore.snapshot()
                guard let caughtUp = await projectionObserver(for: window).waitForProjection(
                    afterGeneration: 0, through: catalog.publicationSequence, timeout: .seconds(15)
                ), projectionState(for: window).catalogCheckpoint != nil else {
                    releaseAllGates()
                    throw Failure.timedOut("bridge catch-up with catalog baseline through \(catalog.publicationSequence)")
                }
                return caughtUp
            }

            func recordProjectionEvents(_ window: WindowState) -> ProjectionEventRecorder {
                guard let bridge = window.domainWorkspacePresentationBridgeForTesting else {
                    preconditionFailure("Window fixture is missing its projection bridge")
                }
                let recorder = ProjectionEventRecorder(bridge: bridge)
                projectionEventRecorders.append(recorder)
                return recorder
            }

            /// Captures the real active-ID emission count, then waits until the route subscription has
            /// consumed every emission through that fixed target.
            func acknowledgeRouteConsumption(_ recorder: SelectionRecorder) async throws {
                let target = recorder.emittedIDs.count
                if let signal = recorder.signalWhenConsumed(through: target) {
                    try await wait(signal)
                }
                XCTAssertGreaterThanOrEqual(recorder.consumedIDs.count, target)
            }

            /// WindowState's active-ID observer also schedules on RunLoop.main. Enqueueing directly on
            /// that scheduler acknowledges all observer work scheduled before this call without adding
            /// another route model or relying on a final-state-only wait.
            func acknowledgeWindowObservers(_: WindowState) async throws {
                let acknowledged = Signal("window active-ID observers drained")
                RunLoop.main.schedule { acknowledged.fire() }
                try await wait(acknowledged)
            }

            @discardableResult
            func assertNoUnsolicitedSelection(
                _ recorder: SelectionRecorder,
                routeStart: Int,
                context: String,
                file: StaticString = #filePath,
                line: UInt = #line
            ) -> Bool {
                let nonSystemIDs = Set(seeds.filter { !$0.isSystemWorkspace }.map(\.id))
                let emitted = recorder.emittedIDs.compactMap(\.self).filter { nonSystemIDs.contains($0) }
                XCTAssertTrue(emitted.isEmpty, "\(context): unsolicited non-System emission \(emitted)", file: file, line: line)
                let consumed = recorder.consumedIDs.compactMap(\.self).filter { nonSystemIDs.contains($0) }
                XCTAssertTrue(consumed.isEmpty, "\(context): route consumed non-System \(consumed)", file: file, line: line)
                let routes = recorder.routes.dropFirst(routeStart)
                let publishedMain = routes.contains(.main)
                XCTAssertFalse(publishedMain, "\(context): post-chooser .main publication \(Array(routes))", file: file, line: line)
                return emitted.isEmpty && consumed.isEmpty && !publishedMain
            }

            // MARK: Canonical updates

            /// Commits a new canonical record through a distinct authority window (no self-echo bypass)
            /// and waits for the window's bridge to apply it.
            @discardableResult
            func commitWorkspace(
                named name: String, isSystem: Bool = false, window: WindowState, awaitProjection: Bool = true
            ) async throws -> WorkspaceModel {
                let model = Self.model(id: UUID(), name: name, isSystem: isSystem)
                let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -11280)
                _ = try await client.create(model, fileURL: workspaceURL(for: model), operationID: UUID())
                if awaitProjection { try await awaitCatalogProjection(window) }
                return model
            }

            func restoreEntry(
                for workspaceID: UUID?, window: WindowState,
                workspaceName: String? = nil, primaryRepoPath: String? = nil,
                isSystemWorkspace: Bool? = nil
            ) -> WindowSessionEntry {
                let seed = workspaceID.flatMap { id in seeds.first { $0.id == id } }
                return WindowSessionEntry(
                    windowKind: window.kind,
                    workspaceID: workspaceID,
                    workspaceName: workspaceName ?? seed?.name,
                    isSystemWorkspace: isSystemWorkspace ?? seed?.isSystemWorkspace ?? false,
                    isEphemeral: false,
                    primaryRepoPath: primaryRepoPath,
                    lastFocused: true,
                    workspaceInstanceNumber: nil
                )
            }

            /// Re-stamps a real runtime snapshot so ordering/completeness permutations keep real records.
            func catalog(
                _ base: DomainWorkspaceCatalogSnapshot,
                sequence: UInt64,
                catalogRevision: UInt64,
                bootstrapped: Bool = true,
                health: DomainAuthorityHealth = .writable,
                dropping: Set<UUID> = [],
                unavailable: Set<UUID> = []
            ) -> DomainWorkspaceCatalogSnapshot {
                DomainWorkspaceCatalogSnapshot(
                    runtimeIdentity: base.runtimeIdentity, isBootstrapped: bootstrapped, publicationSequence: sequence,
                    catalogRevision: catalogRevision, health: health,
                    workspaces: base.workspaces.filter { !dropping.contains($0.document.workspaceID) },
                    unavailableWorkspaceIDs: unavailable
                )
            }

            func decoded(_ snapshot: DomainWorkspaceCatalogSnapshot) throws -> [WorkspaceModel] {
                try snapshot.workspaces.map {
                    try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                        documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL
                    )
                }
            }

            private func nextSequence() -> UInt64 {
                publicationSequence += 1
                return publicationSequence
            }

            private func revisions(_ models: [WorkspaceModel], dirty: Set<UUID>, sequence: UInt64) -> [UUID: DomainRevisionState] {
                Dictionary(uniqueKeysWithValues: models.map { model in
                    (model.id, DomainRevisionState(
                        workingRevision: sequence,
                        savedRevision: dirty.contains(model.id) ? sequence - 1 : sequence,
                        dirtyRevision: dirty.contains(model.id) ? sequence : nil
                    ))
                })
            }

            /// Production full projection with explicit revision inputs and no file-URL mappings.
            func project(
                _ manager: WorkspaceManagerViewModel,
                _ models: [WorkspaceModel],
                dirty: Set<UUID> = [],
                preferred: UUID? = nil
            ) {
                let sequence = nextSequence()
                manager.applyDomainWorkspaceProjection(
                    models,
                    fileURLsByWorkspaceID: [:],
                    revisionsByWorkspaceID: revisions(models, dirty: dirty, sequence: sequence),
                    digestsByWorkspaceID: Dictionary(uniqueKeysWithValues: models.map { ($0.id, "digest-\($0.id)") }),
                    healthByWorkspaceID: Dictionary(uniqueKeysWithValues: models.map { ($0.id, DomainAuthorityHealth.writable) }),
                    catalogRevision: sequence,
                    preferredActiveWorkspaceID: preferred,
                    publicationSequence: sequence
                )
            }

            /// Metadata-only projection with unchanged digests.
            func projectMetadata(
                _ manager: WorkspaceManagerViewModel,
                _ models: [WorkspaceModel],
                dirty: Set<UUID> = []
            ) {
                let sequence = nextSequence()
                let revisions = revisions(models, dirty: dirty, sequence: sequence)
                let digests = Dictionary(uniqueKeysWithValues: models.map { ($0.id, "digest-\($0.id)") })
                let health = Dictionary(uniqueKeysWithValues: models.map { ($0.id, DomainAuthorityHealth.writable) })
                manager.applyDomainAuthorityMetadataProjection(
                    revisionsByWorkspaceID: revisions, digestsByWorkspaceID: digests, healthByWorkspaceID: health,
                    catalogRevision: sequence, publicationSequence: sequence
                )
            }

            // MARK: Cleanup

            func releaseAllGates() {
                gates.forEach { $0.release() }
            }

            /// Joined teardown on every exit: gates → hooks → owned work → observers → bridge →
            /// window teardown and drains → polling/runtime → writers → defaults → storage.
            func shutdown() async {
                guard !didShutdown else { return }
                didShutdown = true
                // Close before releasing startup so a failure path cannot dispatch late restore work.
                for window in windows where !tornDownWindowIDs.contains(window.windowID) {
                    window.beginClose()
                }
                releaseAllGates()
                await bootstrapGate?.release()
                if let runtime { await runtime.workspaceStore.testSetBeforeBootstrapPersistence(nil) }
                for manager in windows.map(\.workspaceManager) + managers {
                    manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                    manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                    manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting(nil)
                    manager.setCatalogRecordDecodeFailureForTesting(nil)
                    manager.beforeAuthorityRestoreSavedReadForTesting = nil
                    manager.beforeFailedSaveCatalogApplicationForTesting = nil
                    for id in manager.pendingConsolidatedRestoreIDs {
                        manager.setActiveConsolidatedRestoreProtectionForTesting(id, isProtected: false)
                    }
                }
                for window in windows {
                    window.domainWorkspacePresentationBridgeForTesting?.afterCatalogReloadForTesting = nil
                    window.domainWorkspacePresentationBridgeForTesting?.catalogPreparationDidFinishForTesting = nil
                    await window.workspaceFileContextStore.setRootLoadWillReturnHandlerForTesting(nil)
                    window.workspaceManager.postSwitchGitDataLoadShutdownWillJoinForTesting = nil
                }
                if let runtimeStartTask {
                    do { try await runtimeStartTask.value } catch { XCTFail("Fixture runtime start failed: \(error)") }
                }
                if bootstrapGate != nil, let runtime {
                    let joined = await runtime.workspaceStore.snapshot()
                    XCTAssertTrue(joined.isBootstrapped, "Released shared bootstrap must join before storage removal")
                }
                runtimeStartTask = nil
                bootstrapGate = nil
                // Closing a presenter deliberately leaves independent Agent writers alive.
                // Include windows that the test already closed, even when they had no roots.
                for window in windows {
                    if let host = window.detachedAgentExecutionAtClose?.host {
                        ownAgentHostForCleanup(host)
                    }
                }
                for join in ownedJoins {
                    await join()
                }
                ownedJoins.removeAll()
                for window in windows {
                    await window.workspaceManager.awaitInitialized()
                }
                chooserRecorders.forEach { $0.detach() }
                chooserRecorders.removeAll()
                recorders.forEach { $0.detach() }
                recorders.removeAll()
                projectionEventRecorders.forEach { $0.detach() }
                projectionEventRecorders.removeAll()
                for route in routes {
                    route.setWorkspaceRouteConsumptionHandlerForTesting(nil)
                }
                routes.removeAll()
                var closingStores: [ObjectIdentifier: WorkspaceFileContextStore] = [:]
                for window in windows {
                    let store = window.workspaceFileContextStore
                    closingStores[ObjectIdentifier(store)] = store
                    let manager = window.workspaceManager
                    await window.joinDomainWorkspaceBridgeForTesting()
                    if !tornDownWindowIDs.contains(window.windowID) {
                        await window.tearDown()
                    }
                    await manager.waitUntilPostSwitchGitDataLoadComplete()
                    await manager.debugDrainScheduledSaves()
                    for workspace in manager.workspaces where !workspace.isEphemeral {
                        await manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
                    }
                    if let registry = window.workspaceRuntimeRegistry {
                        let attached = await registry.runtime(for: .window(window.windowID))
                        XCTAssertNil(attached, "A closed window must release its viewport")
                    }
                }
                for store in closingStores.values {
                    do {
                        try await AsyncTestWait.waitUntil("all fixture windows and idle Agent hosts release their roots") {
                            await store.roots().isEmpty
                        }
                    } catch {
                        XCTFail("Fixture root cleanup failed: \(error)")
                    }
                }
                windows.removeAll()
                projectionObserversByWindowID.removeAll()
                for manager in managers {
                    await manager.debugDrainScheduledSaves()
                    manager.prepareForWindowClose()
                    await manager.awaitRootReconciliationShutdown()
                }
                managers.removeAll()
                await polling.shutdown()
                if !networkWasRunning { await ServerNetworkManager.shared.stop() }
                if let runtime {
                    let result = await runtime.shutdown()
                    XCTAssertEqual(result.finalLifecycle, .stopped)
                }
                runtime = nil
                for seed in seeds {
                    let document = workspaceURL(for: seed)
                    await WorkspaceDiskWriterComposition.processWriter.flush(url: document)
                    if canRemoveStorage {
                        await AgentSessionDataService.shared.test_drainWorkspaceSidecarIO(
                            forAgentSessionsFolder: document.deletingLastPathComponent().appendingPathComponent("AgentSessions", isDirectory: true)
                        )
                    }
                }
                await WorkspaceDiskWriterComposition.processWriter.flush(url: indexURL)
                if changedDefaults {
                    restore(previousStoragePreference, forKey: "GlobalCustomStorageURL")
                    restore(previousOnboardingPreference, forKey: "agentOnboardingHasSeen")
                }
                guard canRemoveStorage else { return }
                do {
                    if FileManager.default.fileExists(atPath: base.path) {
                        try FileManager.default.removeItem(at: base)
                    }
                } catch {
                    XCTFail("Fixture directory cleanup failed: \(error)")
                }
            }

            private func restore(_ value: Any?, forKey key: String) {
                if let value {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }

            private actor EmptyModelClient: CodexModelListingClient {
                func listModels(limit: Int) async throws -> [CodexAppServerClient.RemoteModel] {
                    []
                }

                func stop() async {}
            }
        }
    }
#endif
