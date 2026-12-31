import Combine
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptTestSupport
import RepoPromptVCS
import RepoPromptWorkspaceContext
import XCTest

@MainActor
extension SessionAdminInventoryReadTests {
    func testCommandCenterCensusWitnessesPreparedOwnerWithoutPresentationOrAuthority() async throws {
        try await assertExactTargetFlow(placement: "historical", checksLookout: true)
    }

    func testLinkToInactiveSavedTabRequiresProofOfUnrelatedTemporaryWorkspaceAbsence() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let root = directory.appendingPathComponent("workspaces", isDirectory: true)
            let unrelated = root.appendingPathComponent("unrelated", isDirectory: true)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
            let missing = WorkspaceIndexEntry(
                id: UUID(), name: "Unrelated", customStoragePath: unrelated, isSystemWorkspace: false, isHiddenInMenus: false
            )
            try JSONEncoder().encode([missing]).write(to: root.appendingPathComponent("workspacesIndex.json"))
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "saved-link-\(UUID())", storageDirectory: directory,
                workspaceStorageDirectory: root, eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            try await runtime.start()
            do {
                try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                    let observerID = UUID(), targetID = UUID()
                    let fixture = try await LoadedWindowFixture.make(
                        activeID: observerID, parentID: nil, stashedID: targetID, processRuntime: runtime, commitCarriersBeforeActivation: true
                    )
                    let manager = WindowStatesManager.shared
                    manager.attachAgentSessionLinkBridge()
                    let host = SessionAdminWindowsStructureHost()
                    @MainActor func cleanup() async {
                        _ = await host.stopLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                        manager.sessionLinkHost.schedulePreparedOversightCleanup()
                        await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                        await fixture.cleanup()
                    }
                    do {
                        let workspace = try XCTUnwrap(fixture.carriers)
                        let tab = try XCTUnwrap(workspace.stashedTabs.first?.tab)
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: targetID, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name,
                            agentKind: AgentProviderKind.claudeCode.rawValue
                        ), for: workspace)
                        let before = await runtime.workspaceStore.snapshot()
                        XCTAssertEqual(before.unavailableWorkspaceIDs, [missing.id])
                        let refused = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                        guard case let .failed(message) = refused, message.hasPrefix("workspace_catalog_incomplete:") else {
                            throw SessionAdminHostError.invalid("An existing parent must block saved lookup: \(refused)")
                        }
                        XCTAssertFalse(manager.sessionLinkHost.hasPreparedRuntime(targetID))
                        let link = await AgentSessionLinkRuntimeBridge.shared.delegationActiveLink(
                            observerSessionID: observerID, targetSessionID: targetID
                        )
                        XCTAssertNil(link)

                        // Only the on-disk evidence changes; the unavailable registration stays in the catalog.
                        try FileManager.default.removeItem(at: unrelated)
                        let result = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                        guard case .linked = result else { throw SessionAdminHostError.invalid("Saved link failed: \(result)") }
                        let command = try XCTUnwrap(SessionAdminWindows.command(for: targetID))
                        XCTAssertEqual(command.identity.workspaceID, workspace.id)
                        XCTAssertEqual(command.writer.session.tabID, tab.id)
                        XCTAssertEqual(fixture.window.promptManager.activeComposeTabID, workspace.activeComposeTabID)
                        XCTAssertNil(fixture.window.agentModeViewModel.sessions[tab.id])
                        let after = await runtime.workspaceStore.snapshot()
                        XCTAssertEqual(after.unavailableWorkspaceIDs, before.unavailableWorkspaceIDs)
                        XCTAssertEqual(after.catalogRevision, before.catalogRevision)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: unrelated.path))
                    } catch {
                        await cleanup()
                        throw error
                    }
                    await cleanup()
                }
            } catch {
                _ = await runtime.shutdown()
                throw error
            }
            _ = await runtime.shutdown()
        }
    }

    func testCanonicalSavedOwnerIsReleasedAfterLinkRetirement() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let observerID = UUID(), targetID = UUID()
            let observerTab = ComposeTabState(name: "Observer", activeAgentSessionID: observerID)
            let historical = ComposeTabState(name: "Historical carrier", activeAgentSessionID: UUID())
            var workspace = WorkspaceModel(name: "Saved host retirement", repoPaths: [])
            workspace.composeTabs = [observerTab, historical]
            workspace.activeComposeTabID = observerTab.id
            // The observer and target must use the same runtime for the exact carrier proof.
            try await CanonicalSavedWorkspaceFixture.run(workspace) { canonical in
                let window = WindowState(domainRuntime: AppDomainRuntimeComposition.shared.runtime)
                WindowStatesManager.shared.registerWindowState(window)
                let observerVM = window.agentModeViewModel
                let cleanup: @MainActor () async -> Void = {
                    await observerVM.test_retireAndCancelFixture()
                    await window.tearDown()
                    WindowStatesManager.shared.unregisterWindowState(window)
                }
                do {
                    for (id, tab) in [(observerID, observerTab), (targetID, historical)] {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(
                            AgentSession(id: id, workspaceID: canonical.id, composeTabID: tab.id, name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue),
                            for: canonical
                        )
                    }
                    await window.workspaceManager.awaitInitialized()
                    let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                    let refreshed = await projection.refreshForAgentAdmission()
                    XCTAssertTrue(refreshed)
                    let switched = await window.workspaceManager.switchWorkspace(to: canonical, saveState: false)
                    XCTAssertTrue(switched.didSwitch)
                    let observer = await observerVM.ensureSessionReady(tabID: observerTab.id, expectedWorkspaceID: canonical.id)
                    XCTAssertTrue(observer.permitsBoundOperationAndSave)
                    let manager = WindowStatesManager.shared
                    manager.attachAgentSessionLinkBridge()
                    let host = SessionAdminWindowsStructureHost()
                    let windowCount = WindowState.windowCounter
                    let result = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    guard case .linked = result else { throw SessionAdminHostError.invalid("Canonical saved link failed: \(result)") }
                    let command = try XCTUnwrap(SessionAdminWindows.command(for: targetID))
                    let executable = try XCTUnwrap(command.writer.scope.executableHost)
                    XCTAssertEqual(executable.route.identity.kind, .independent)
                    XCTAssertEqual(command.writer.session.tabID, historical.id)
                    XCTAssertEqual(command.writer.session.activeAgentSessionID, targetID)
                    XCTAssertEqual(WindowState.windowCounter, windowCount)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, observerTab.id)
                    XCTAssertNil(observerVM.sessions[historical.id])
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    XCTAssertTrue(command.isCurrent, "A valid link must keep its original idle owner")
                    let stopped = await host.stopLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    guard case .stopped = stopped else { throw SessionAdminHostError.invalid("Canonical saved unlink failed: \(stopped)") }
                    manager.sessionLinkHost.schedulePreparedOversightCleanup()
                    try await AsyncTestWait.waitUntil("unlink drains original saved host", timeout: 5) {
                        executable.scope.hasReleasedWriterClaims && executable.scope.retainedDrain == nil && executable.route.isClosing
                    }
                    XCTAssertFalse(command.isCurrent)
                    XCTAssertNil(try SessionAdminWindows.command(for: targetID))
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    }

    func testRetiringManagedSavedLaneKeepsItsHostThroughArchiveAndReleasesIt() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let observerID = UUID(), targetID = UUID()
            let observerTab = ComposeTabState(name: "Observer", activeAgentSessionID: observerID)
            let targetTab = ComposeTabState(name: "Managed lane", activeAgentSessionID: targetID)
            var workspace = WorkspaceModel(name: "Saved lane archive", repoPaths: [])
            workspace.composeTabs = [observerTab, targetTab]
            workspace.activeComposeTabID = observerTab.id
            try await CanonicalSavedWorkspaceFixture.run(workspace) { canonical in
                let manager = WindowStatesManager.shared
                let host = SessionAdminWindowsStructureHost()
                let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
                let workspaceID = canonical.id
                manager.attachAgentSessionLinkBridge()
                manager.sessionLinkHost.beginPreparedOversightPreparation(observerID)
                let cleanup: @MainActor () async -> Void = {
                    await store.testSetBeforeWorkingPersistence(nil)
                    await store.testSetBeforeSavedPersistence(nil)
                    _ = await host.stopLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    manager.sessionLinkHost.endPreparedOversightPreparation(observerID)
                    await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    let sessionIDs = Set([observerID, targetID])
                    let owners = AgentSessionRuntimeStore.shared.retainedExecutionHosts.filter { owner in
                        owner.workspaceActivation?.retainedCarrierSessionID.map(sessionIDs.contains) == true
                    }
                    for owner in owners {
                        guard let id = owner.workspaceActivation?.retainedCarrierSessionID else { continue }
                        _ = manager.sessionLinkHost.startSavedHostRetirement(owner, sessionID: id, destructive: false)
                    }
                    try? await AsyncTestWait.waitUntil("saved lane fixture releases both hosts", timeout: 5) {
                        owners.allSatisfy { $0.scope.hasReleasedWriterClaims && $0.scope.retainedDrain == nil }
                    }
                }
                do {
                    for (id, tab) in [(observerID, observerTab), (targetID, targetTab)] {
                        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                            id: id, workspaceID: workspaceID, composeTabID: tab.id, name: tab.name,
                            agentKind: AgentProviderKind.claudeCode.rawValue, lastRunState: AgentSessionRunState.idle.rawValue,
                            createdByOverseerSessionID: id == targetID ? observerID : nil
                        ), for: canonical)
                    }
                    let observer = try await manager.sessionLinkHost.prepareSavedOversightTarget(observerID, isStillAuthorized: { true }).get()
                    let endpoint = try XCTUnwrap(observer.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: observerTab.id))
                    let linked = await host.addLink(observer: observerID, target: targetID, isStillAuthorized: { true })
                    guard case .linked = linked else { throw SessionAdminHostError.invalid("Managed saved link failed: \(linked)") }
                    let command = try XCTUnwrap(SessionAdminWindows.command(for: targetID))
                    let executable = try XCTUnwrap(command.writer.scope.executableHost)
                    XCTAssertEqual(executable.workspaceActivation?.savedCarrierSessionID, targetID)
                    let initialSnapshot = await store.canonicalWorkspaceSnapshot(workspaceID)
                    XCTAssertNil(try XCTUnwrap(initialSnapshot).revisions.dirtyRevision)

                    // The link is gone when the archive reaches its journal write. Let ordinary
                    // unlinked-host cleanup finish a pass before authorizing that write.
                    await store.testSetBeforeWorkingPersistence { id in
                        guard id == workspaceID else { return }
                        await MainActor.run {
                            let activity = manager.workspaceActivityCoordinator
                            if let lease = activity.beginActivation(workspaceID: id) {
                                activity.endActivation(lease)
                                XCTFail("The canonical archive must fence activation through its journal write")
                            }
                            manager.sessionLinkHost.schedulePreparedOversightCleanup()
                        }
                        await manager.sessionLinkHost.preparedOversightCleanupTask?.value
                    }
                    let savedCheckpoint = expectation(description: "Archive reached its final workspace file write")
                    let targetTabID = targetTab.id
                    await store.testSetBeforeSavedPersistence { id in
                        guard id == workspaceID else { return }
                        defer { savedCheckpoint.fulfill() }
                        let claimHeld = await MainActor.run {
                            AgentSessionRuntimeStore.shared.hasLaneArchiveClaim(.init(workspaceID: workspaceID, tabID: targetTabID, sessionID: targetID))
                        }
                        XCTAssertTrue(claimHeld)
                        do {
                            try await AsyncTestWait.waitUntil("archive releases its dedicated route before the file write", timeout: 5) {
                                await MainActor.run {
                                    executable.scope.hasReleasedWriterClaims && executable.scope.retainedDrain == nil && executable.route.isClosing
                                }
                            }
                        } catch {
                            XCTFail(error.localizedDescription)
                        }
                    }
                    let retired = await AgentSessionLinkRuntimeBridge.shared.retireLane(observerEndpoint: endpoint, targetSessionID: targetID)
                    guard retired == .retired(sessionID: targetID) else {
                        throw SessionAdminHostError.invalid("Managed saved lane archive failed: \(retired)")
                    }
                    let activity = manager.workspaceActivityCoordinator
                    let lease = try XCTUnwrap(activity.beginActivation(workspaceID: workspaceID))
                    activity.endActivation(lease)
                    await fulfillment(of: [savedCheckpoint], timeout: 1)
                    XCTAssertTrue(executable.scope.isRetiring, "Committed archive starts the dedicated host drain")
                    let snapshot = await store.canonicalWorkspaceSnapshot(workspaceID)
                    let document = try XCTUnwrap(snapshot?.document)
                    let archived = try JSONDecoder().decode(WorkspaceModel.self, from: document.documentBytes)
                    XCTAssertEqual(archived.stashedTabs.map(\.tab.id), [targetTab.id])
                    XCTAssertEqual(archived.composeTabs.map(\.id), [observerTab.id])
                    XCTAssertFalse(command.isCurrent)
                    XCTAssertTrue(observer.isCurrent)
                } catch {
                    await cleanup()
                    throw error
                }
                await cleanup()
            }
        }
    }

    func testPreparedOwnerRetirementBlocksAdmissionAndResumesLatestVisitAfterDrain() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "retire-during-visit")
    }

    func testPreparedOwnerFailedFinalSaveRetainsWriterAndVisitUntilExplicitRetry() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "retire-save-failure")
    }

    func testPreparedOwnerHandoffSaveFailureRetainsWriterWithoutCleanupRetryLoop() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "handoff-save-failure")
    }

    func testPreparedOwnerDeletionCommitReleasesPreviouslyBlockedDrain() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "delete-during-drain")
    }

    func testPreparedSavedOwnerHandsOffWhenUserVisitsHistory() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "visit")
    }

    func testPreparedSavedOwnerIsReleasedWhenUserRebindsCarrier() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "rebind")
    }

    func testPreparedSavedOwnerQuitDoesNotJoinBlockedWriterPastDeadline() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "blocked-termination")
    }

    func testPreparedSavedOwnerUsesLiveConnectionAuthorityAcrossDisconnectAndReconnect() async throws {
        try await assertExactTargetFlow(placement: "historical", checksConnectionChanges: true)
    }

    func testActiveManagedRunSurvivesCarrierSessionSwitch() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "switch", deferredFixturePublication: true)
    }

    func testActiveManagedRunSurvivesUnstash() async throws {
        try await assertExactTargetFlow(placement: "stashed", duringRun: "unstash")
    }

    func testActiveManagedRunAndSettingsLeaseSurviveSourceWindowClose() async throws {
        try await assertExactTargetFlow(placement: "inactive", duringRun: "close")
    }

    func testVisitDuringManagedRunAutomaticallyHandsOffAfterCompletion() async throws {
        try await assertExactTargetFlow(placement: "historical", retirement: "visit-during", duringRun: "visit")
    }

    func testExactTargetApprovalAfterRequesterReconnectUsesProductionCatalog() async throws {
        try await assertExactTargetFlow(placement: "current", reconnectBeforeActivation: true)
    }

    func testManagedTaskOutlivesSixtySecondWatchAndStillResumesRequester() async throws {
        try await assertExactTargetFlow(placement: "historical", longWatch: true)
    }

    func testRearmedWatchStopsOnFailureWithoutDuplicateResult() async throws {
        try await assertExactTargetFlow(placement: "historical", longWatch: true, terminalStatus: .failed)
    }

    func testRearmedWatchAndActiveOwnerStopOnRevoke() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "revoke-active", longWatch: true)
    }

    func testRearmedWatchAndActiveOwnerStopOnDeletion() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "delete-active", longWatch: true)
    }

    func testRearmedWatchAndActiveOwnerStopWithinShutdownBudget() async throws {
        try await assertExactTargetFlow(placement: "historical", duringRun: "shutdown-active", longWatch: true)
    }

    func testOrdinaryTreeProductionReadAvoidsHistoryAndKeepsCrossWorkspaceLoadedAncestryAndEdges() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let root = UUID()
            let child = UUID()
            let stashed = UUID()
            let first = try await LoadedWindowFixture.make(activeID: root, parentID: nil)
            var second: LoadedWindowFixture?
            do {
                let other = try await LoadedWindowFixture.make(activeID: child, parentID: root, stashedID: stashed)
                second = other
                XCTAssertNotEqual(first.window.windowID, other.window.windowID, "headless windows must have distinct registered identities")
                XCTAssertTrue(WindowStatesManager.shared.allWindows.contains { $0 === first.window })
                XCTAssertTrue(WindowStatesManager.shared.allWindows.contains { $0 === other.window })
                XCTAssertFalse(first.window.isClosing)
                XCTAssertFalse(other.window.isClosing)
                // Both window activations are now complete; publish the test carriers together.
                try await first.installCarriers()
                try await other.installCarriers()
                let firstWorkspace = try XCTUnwrap(first.window.workspaceManager.activeWorkspace)
                let otherWorkspace = try XCTUnwrap(other.window.workspaceManager.activeWorkspace)
                XCTAssertNotEqual(firstWorkspace.id, otherWorkspace.id)
                XCTAssertEqual(firstWorkspace.composeTabs.compactMap(\.activeAgentSessionID), [root], "root carrier precondition")
                XCTAssertEqual(otherWorkspace.composeTabs.compactMap(\.activeAgentSessionID), [child], "cross-workspace child carrier precondition")
                XCTAssertEqual(otherWorkspace.stashedTabs.compactMap(\.tab.activeAgentSessionID), [stashed], "archived carrier precondition")
                XCTAssertNotNil(first.window.agentModeViewModel.test_ownerValidatedSessionIndex[root])
                XCTAssertNotNil(other.window.agentModeViewModel.test_ownerValidatedSessionIndex[child])
                XCTAssertNotNil(other.window.agentModeViewModel.test_ownerValidatedSessionIndex[stashed])
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [first.window, other.window] }, links: {
                    (
                        [.init(
                            linkID: UUID(),
                            generation: 1,
                            observerSessionID: root,
                            targetSessionID: child,
                            displayName: nil,
                            capabilities: [],
                            createdAt: Date()
                        )],
                        [.init(observerSessionID: child, targetSessionID: stashed)]
                    )
                })
                let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
                let scope = try grant(runtime: runtime, caller: root, kind: .tree(rootSessionID: root))
                var filter = DomainAgentSessionInventoryFilter()
                filter.workspaceID = try XCTUnwrap(other.window.workspaceManager.activeWorkspaceID)
                let read = AgentSessionInventoryRead.scoped(chain: [scope], filter: filter)
                XCTAssertTrue(read.loadedOnly)
                XCTAssertNil(read.workspaceID, "output workspace must not remove the root or cross-workspace endpoints")
                let snapshot = try await source.snapshot(read: read)
                let queries = await scanner.capturedQueries()
                XCTAssertTrue(queries.isEmpty)
                XCTAssertNotNil(snapshot.records[root], "root record \(root) disappeared despite its current carrier")
                XCTAssertNotNil(snapshot.records[child], "cross-workspace child record \(child) disappeared")
                XCTAssertNotNil(snapshot.records[stashed], "archived record \(stashed) disappeared")
                XCTAssertEqual(Set(snapshot.records.keys), Set([root, child, stashed]))
                XCTAssertTrue(snapshot.isInTree(child, rootSessionID: root))
                XCTAssertTrue(snapshot.isInTree(stashed, rootSessionID: root))
                XCTAssertTrue(snapshot.records[stashed]?.isArchived == true)
                XCTAssertFalse(snapshot.isComplete)
                XCTAssertFalse(snapshot.isMissing(UUID()))
                let view = snapshot.restricted(to: Set(snapshot.records.keys))
                XCTAssertEqual(view.edges.count, 2, "live and durable same-tree endpoints must survive across workspaces")
                await other.cleanup()
                second = nil
                await first.cleanup()
            } catch {
                if let second { await second.cleanup() }
                await first.cleanup()
                throw error
            }
        }
    }

    func testExactGetAndCensusChooseTheSameCarrierBeforeFilteringRequestedIDs() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let a = UUID(), b = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: b, parentID: nil)
            do {
                var workspace = try XCTUnwrap(fixture.carriers)
                let x = ComposeTabState(name: "X fallback")
                var y = try XCTUnwrap(workspace.composeTabs.first)
                y.name = "Y explicit"
                y.isPinned = true
                y.sidebarGroup = "Y group"
                y.sidebarGroupOrder = 7
                fixture.indexEntries = [
                    a: carrierEntry(a, tabID: x.id, savedAt: 10),
                    b: carrierEntry(b, tabID: x.id, savedAt: 20)
                ]
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [fixture.window] }, links: { ([], []) })
                for tabs in [[x, y], [y, x]] {
                    workspace.composeTabs = tabs
                    fixture.carriers = workspace
                    try await fixture.installCarriers()
                    let census = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(census.records.keys), Set([a, b]))
                    XCTAssertEqual(census.records[a]?.name, x.name)
                    XCTAssertEqual(census.records[b]?.name, y.name)
                    for ids in [Set([a]), Set([b]), Set([a, b])] {
                        let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: ids))
                        XCTAssertEqual(Set(exact.records.keys), ids)
                        for id in ids {
                            XCTAssertEqual(exact.records[id], census.records[id])
                        }
                    }
                    let result = try await carrierGet(source, sessionID: b, workspaceID: workspace.id)
                    let row = try XCTUnwrap(result["session"]?.objectValue)
                    XCTAssertEqual(row["name"], .string(y.name))
                    XCTAssertEqual(row["pinned"], .bool(true))
                    XCTAssertEqual(row["group"], .string("Y group"))
                    XCTAssertEqual(row["group_order"], .int(7))
                }
                let scans = await scanner.capturedQueries()
                let direct = await scanner.capturedDirectQueries()
                XCTAssertTrue(scans.isEmpty && direct.isEmpty)
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testExactLiveAddressSurvivesStaleMetadataButPersistedLiveConflictIsIncomplete() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let b = UUID(), c = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: b, parentID: nil)
            do {
                var workspace = try XCTUnwrap(fixture.carriers)
                let x = ComposeTabState(name: "Stale metadata address")
                var y = try XCTUnwrap(workspace.composeTabs.first)
                y.name = "Live carrier"
                y.activeAgentSessionID = nil
                workspace.composeTabs = [x, y]
                fixture.carriers = workspace
                fixture.indexEntries = [c: carrierEntry(c, tabID: x.id)]
                try await fixture.installCarriers()
                let live = AgentModeViewModel.TabSession(tabID: y.id)
                live.installPersistentSessionBinding(.init(tabID: y.id, sessionID: c, workspaceID: workspace.id))
                live.runState = .running
                fixture.window.agentModeViewModel.test_installLiveSession(live)
                let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { [fixture.window] }, links: { ([], []) })
                let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [c]))
                let census = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(exact.records[c], census.records[c])
                XCTAssertEqual(exact.records[c]?.name, y.name)
                XCTAssertEqual(exact.records[c]?.runState, .running)

                // Presentation still prefers C, but B's persisted claim is real authority conflict.
                y.activeAgentSessionID = b
                workspace.composeTabs = [x, y]
                fixture.carriers = workspace
                try await fixture.installCarriers()
                fixture.window.agentModeViewModel.test_installLiveSession(live)
                try await assertCarrierReadIncomplete(source, sessionIDs: [c])
                let result = try await carrierGet(source, sessionID: c, workspaceID: workspace.id)
                XCTAssertEqual(result["code"], .string("ambiguous_binding"))
                XCTAssertNil(result["session"])
                XCTAssertNil(result["sessions"])
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testNilBoundArchivedCarrierRanksMetadataWithoutPromotingTheHistoryOnlyLoser() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let window = try XCTUnwrap(windows.first)
                let active = UUID(), older = UUID(), newer = UUID()
                let activeTab = ComposeTabState(name: "Active carrier", activeAgentSessionID: active)
                let archived = ComposeTabState(name: "Archived carrier")
                var workspace = WorkspaceModel(name: "Archived metadata ranking", repoPaths: [], ephemeralFlag: true, composeTabs: [activeTab])
                workspace.stashedTabs = [StashedTab(tab: archived)]
                let entries = [
                    active: carrierEntry(active, tabID: activeTab.id),
                    older: carrierEntry(older, tabID: archived.id, savedAt: 10),
                    newer: carrierEntry(newer, tabID: archived.id, savedAt: 20)
                ]
                let scanner = Scanner()
                await scanner.setWorkspaces([.init(
                    workspaceDir: URL(fileURLWithPath: "/tmp/inventory-archived-carrier"),
                    workspaceName: workspace.name, workspaceID: workspace.id,
                    records: [directRecord(id: older, parent: nil, workspace: workspace.id)],
                    indexReadFailed: false, indexSchemaVersion: nil
                )])
                // This exercises projection, not workspace restoration. Install the value fixture
                // after scanner setup so no durable activation can replace its synthetic metadata.
                installCarrierWindow(window, workspace: workspace, entries: entries)
                let installed = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                XCTAssertEqual(installed.id, workspace.id)
                XCTAssertEqual(installed.stashedTabs.map(\.tab.id), [archived.id])
                XCTAssertNil(installed.stashedTabs.first?.tab.activeAgentSessionID)
                let viewModel = window.agentModeViewModel
                let owner = try XCTUnwrap(viewModel.sessionIndexStore.sessionIndexOwner)
                XCTAssertEqual(owner.workspaceID, workspace.id)
                XCTAssertTrue(viewModel.sessionIndexStore.isOwnerCurrent(owner))
                XCTAssertEqual(Set(viewModel.test_ownerValidatedSessionIndex.keys), Set(entries.keys))
                let preferred = try XCTUnwrap(AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: archived.id, tabName: archived.name, entries: viewModel.sessionIndexStore.ownerValidatedEntries(forTabID: archived.id)))
                XCTAssertEqual(preferred.id, newer)

                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [window] }, links: { ([], []) })
                let census = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(Set(census.records.keys), Set([active, newer]))
                let censusWinner = try XCTUnwrap(census.records[newer])
                for ids in [Set([older]), Set([newer]), Set([older, newer])] {
                    let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: ids))
                    XCTAssertEqual(Set(exact.records.keys), ids.intersection([newer]))
                    XCTAssertNil(exact.records[older])
                    if ids.contains(newer) { XCTAssertEqual(try XCTUnwrap(exact.records[newer]), censusWinner) }
                }
                XCTAssertEqual(censusWinner.name, archived.name)
                XCTAssertTrue(censusWinner.isArchived)
                XCTAssertTrue(censusWinner.isLoaded)
                XCTAssertTrue(censusWinner.organizationStateIsKnown)
                let history = try await source.snapshot(read: .init())
                XCTAssertEqual(Set(history.records.keys), Set([active, older, newer]))
                let historyLoser = try XCTUnwrap(history.records[older])
                XCTAssertFalse(historyLoser.isLoaded)
                XCTAssertFalse(historyLoser.organizationStateIsKnown)
                let historyWinner = try XCTUnwrap(history.records[newer])
                XCTAssertTrue(historyWinner.isLoaded)
                XCTAssertTrue(historyWinner.isArchived)
                XCTAssertTrue(historyWinner.organizationStateIsKnown)
                XCTAssertEqual(historyWinner.name, archived.name)
            }
        }
    }

    func testInactiveCachedWorkspaceCannotOverrideActiveOwnerInventoryOrReviveRemovedCarrier() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID()
                let original = ComposeTabState(name: "Original", activeAgentSessionID: target)
                let cached = WorkspaceModel(
                    name: "Active owner", repoPaths: [], ephemeralFlag: true, composeTabs: [original]
                )
                let peer = WorkspaceModel(name: "Other active workspace", repoPaths: [], ephemeralFlag: true)
                let entries = [target: carrierEntry(target, tabID: original.id)]
                // Model the owning window's committed projections while the other workspace's
                // catalog still holds the original active tab. Real mutation/undo is exercised
                // by the paired production-organizer test; this test covers exact get/census.
                var changed = original
                changed.name = "Renamed"
                changed.isPinned = true
                changed.sidebarGroup = "New group"
                changed.sidebarGroupOrder = 3
                var changedWorkspace = cached
                changedWorkspace.composeTabs = [changed]
                var archivedWorkspace = changedWorkspace
                archivedWorkspace.composeTabs = []
                archivedWorkspace.stashedTabs = [StashedTab(tab: changed)]
                var removedWorkspace = cached
                removedWorkspace.composeTabs = []
                for projected in [changedWorkspace, archivedWorkspace, cached, removedWorkspace] {
                    installCarrierWindow(windows[0], workspace: projected, entries: entries)
                    installCarrierWindow(windows[1], workspace: peer, entries: [:])
                    windows[1].workspaceManager.workspaces.append(cached)
                    for ordered in [windows, Array(windows.reversed())] {
                        let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                        let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [target]))
                        let census = try await source.snapshot(read: .init(workspaceID: cached.id, loadedOnly: true))
                        if projected.composeTabs.isEmpty, projected.stashedTabs.isEmpty {
                            XCTAssertTrue(exact.records.isEmpty)
                            XCTAssertTrue(census.records.isEmpty, "Inactive cached carrier cannot revive a removed active-owner carrier")
                            continue
                        }
                        let record = try XCTUnwrap(exact.records[target])
                        XCTAssertEqual(Set(exact.records.keys), [target])
                        XCTAssertEqual(census.records[target], record)
                        let expected = try XCTUnwrap(projected.composeTabs.first ?? projected.stashedTabs.first?.tab)
                        XCTAssertEqual(record.name, expected.name)
                        XCTAssertEqual(record.isPinned, expected.isPinned)
                        XCTAssertEqual(record.sidebarGroup, expected.sidebarGroup)
                        XCTAssertEqual(record.isArchived, !projected.stashedTabs.isEmpty)
                        let result = try await carrierGet(source, sessionID: target, workspaceID: cached.id)
                        let row = try XCTUnwrap(result["session"]?.objectValue)
                        XCTAssertEqual(row["name"], .string(expected.name))
                        XCTAssertEqual(row["archived"], .bool(!projected.stashedTabs.isEmpty))
                        XCTAssertEqual(windows[1].workspaceManager.workspace(withID: cached.id)?.composeTabs, [original])
                    }
                }
            }
        }
    }

    func testDuplicatePhysicalCarriersFailClosedWithoutPoisoningUnrelatedExactTargets() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), unaffected = UUID()
                let tab = ComposeTabState(name: "Duplicate", activeAgentSessionID: target)
                let other = ComposeTabState(name: "Other carrier", activeAgentSessionID: target)
                let safe = ComposeTabState(name: "Unaffected", activeAgentSessionID: unaffected)
                let base = WorkspaceModel(name: "Duplicates", repoPaths: [], ephemeralFlag: true, composeTabs: [tab, safe])
                let empty = WorkspaceModel(name: "Other workspace", repoPaths: [], ephemeralFlag: true)
                for shape in ["active-active", "active-stash", "same-tab", "another-workspace"] {
                    var first = base, second = empty
                    switch shape {
                    case "active-active": first.composeTabs.append(other)
                    case "active-stash": first.stashedTabs = [StashedTab(tab: other)]
                    case "same-tab": first.composeTabs.append(tab)
                    default: second.composeTabs = [tab]
                    }
                    installCarrierWindow(windows[0], workspace: first, entries: [
                        target: carrierEntry(target, tabID: tab.id), unaffected: carrierEntry(unaffected, tabID: safe.id)
                    ])
                    installCarrierWindow(windows[1], workspace: second, entries: [target: carrierEntry(target, tabID: tab.id)])
                    for ordered in [windows, Array(windows.reversed())] {
                        let scanner = Scanner()
                        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { ordered }, links: { ([], []) })
                        let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [unaffected]))
                        XCTAssertEqual(Set(exact.records.keys), Set([unaffected]), shape)
                        XCTAssertEqual(exact.records[unaffected]?.name, safe.name, shape)
                        try await assertCarrierReadIncomplete(source, sessionIDs: [target])
                        try await assertCarrierReadIncomplete(source)
                        let scans = await scanner.capturedQueries()
                        XCTAssertTrue(scans.isEmpty)
                    }
                }
            }
        }
    }

    func testAmbiguousBindingOmitsOnlyThatSessionAndNeverFallsBackToHistory() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let target = UUID(), healthy = UUID()
                let tabs = [
                    ComposeTabState(name: "First binding", activeAgentSessionID: target),
                    ComposeTabState(name: "Second binding", activeAgentSessionID: target),
                    ComposeTabState(name: "Healthy", activeAgentSessionID: healthy)
                ]
                let workspace = WorkspaceModel(name: "Mixed carriers", repoPaths: [], ephemeralFlag: true, composeTabs: tabs)
                installCarrierWindow(windows[0], workspace: workspace, entries: [:])
                let scanner = Scanner()
                await scanner.setWorkspaces([.init(
                    workspaceDir: URL(fileURLWithPath: "/tmp/inventory-unresolved-history"),
                    workspaceName: workspace.name, workspaceID: workspace.id,
                    records: [directRecord(id: target, parent: nil, workspace: workspace.id)],
                    indexReadFailed: false, indexSchemaVersion: nil
                )])
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { windows }, links: { ([], []) })
                for loadedOnly in [true, false] {
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: loadedOnly))
                    XCTAssertEqual(Set(snapshot.records.keys), [healthy])
                    XCTAssertEqual(snapshot.unresolvedSessions, [target: "ambiguous_binding"])
                    XCTAssertFalse(snapshot.isComplete)
                    XCTAssertFalse(snapshot.recordsComplete)
                    XCTAssertTrue(snapshot.knownSessionIDs.contains(target))
                    XCTAssertFalse(snapshot.isMissing(target))
                }
            }
        }
    }

    func testReplicaSaveDateDriftRetainsSessionAndUsesLatestActivity() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), healthy = UUID()
                let tab = ComposeTabState(name: "Replica", activeAgentSessionID: target)
                let safe = ComposeTabState(name: "Healthy", activeAgentSessionID: healthy)
                let workspace = WorkspaceModel(name: "Replicas", repoPaths: [], ephemeralFlag: true, composeTabs: [tab, safe])
                for (index, window) in windows.enumerated() {
                    installCarrierWindow(window, workspace: workspace, entries: [
                        target: carrierEntry(target, tabID: tab.id, savedAt: Double(20 + index)),
                        healthy: carrierEntry(healthy, tabID: safe.id)
                    ])
                }
                for ordered in [windows, Array(windows.reversed())] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(snapshot.records.keys), [healthy, target])
                    XCTAssertEqual(snapshot.records[target]?.lastActivityAt, Date(timeIntervalSince1970: 21))
                    XCTAssertTrue(snapshot.unresolvedSessions.isEmpty)
                    XCTAssertTrue(snapshot.recordsComplete)
                }
            }
        }
    }

    func testReplicaAwaitingWorkspaceAdoptionDoesNotCauseReplicaMismatch() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), parent = UUID()
                let tab = ComposeTabState(name: "Adopted Replica", activeAgentSessionID: target)
                let workspace = WorkspaceModel(name: "Replicas", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                var populated = carrierEntry(target, tabID: tab.id, savedAt: 25, state: "completed")
                populated.parentSessionID = parent
                installCarrierWindow(windows[0], workspace: workspace, entries: [target: populated])
                // Simulate a second window whose destination owner was installed before host preparation finished.
                installCarrierWindow(windows[1], workspace: workspace, entries: [:])
                windows[1].agentModeViewModel.runtimeSessionStore.setWorkspaceAdoptionPending(true)
                defer { windows[1].agentModeViewModel.runtimeSessionStore.setWorkspaceAdoptionPending(false) }

                let capture = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: [target])
                let awaitingRow = try XCTUnwrap(capture.rows.first { $0.window === windows[1] })
                XCTAssertFalse(awaitingRow.hasCurrentMetadataOwner)

                for ordered in [windows, Array(windows.reversed())] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(snapshot.records.keys), [target])
                    XCTAssertEqual(snapshot.records[target]?.parentSessionID, parent)
                    XCTAssertEqual(snapshot.records[target]?.runState, .completed)
                    XCTAssertTrue(snapshot.unresolvedSessions.isEmpty)
                    XCTAssertTrue(snapshot.recordsComplete)
                }
            }
        }
    }

    /// Defect #4 (#1877): After host adoption clears `isAwaitingWorkspaceAdoption`, `refreshSessionListCache`
    /// populates the index asynchronously (`ownerValidatedSessionListCacheReady == false`). A replica in that
    /// window must not claim `hasCurrentMetadataOwner == true` and trigger `replica_mismatch` against a ready peer,
    /// and flipping readiness must invalidate `WindowFence.isCurrent()`.
    func testPostAdoptionUnreadySessionListCacheYieldsMetadataWithoutReplicaMismatch() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 2) { windows in
                let target = UUID(), parent = UUID()
                let tab = ComposeTabState(name: "Indexing Replica", activeAgentSessionID: target)
                let workspace = WorkspaceModel(name: "Indexing Replicas", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                var populated = carrierEntry(target, tabID: tab.id, savedAt: 25, state: "completed")
                populated.parentSessionID = parent
                installCarrierWindow(windows[0], workspace: workspace, entries: [target: populated])
                // Window 1 has completed workspace adoption (isAwaitingWorkspaceAdoption == false)
                // with a current owner, but its async session-list cache has not finished populating yet.
                installCarrierWindow(windows[1], workspace: workspace, entries: [:])
                let owner1 = try XCTUnwrap(windows[1].agentModeViewModel.sessionIndexStore.sessionIndexOwner)
                windows[1].agentModeViewModel.sessionIndexStore.setSessionListCacheReady(false, for: owner1)
                XCTAssertFalse(windows[1].agentModeViewModel.isAwaitingWorkspaceAdoption)
                XCTAssertFalse(windows[1].agentModeViewModel.ownerValidatedSessionListCacheReady)

                let capture = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: [target])
                let readyRow = try XCTUnwrap(capture.rows.first { $0.window === windows[0] })
                let indexingRow = try XCTUnwrap(capture.rows.first { $0.window === windows[1] })
                XCTAssertTrue(readyRow.hasCurrentMetadataOwner)
                XCTAssertFalse(indexingRow.hasCurrentMetadataOwner)
                XCTAssertTrue(capture.isCurrent())

                for ordered in [windows, Array(windows.reversed())] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { ordered }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                    XCTAssertEqual(Set(snapshot.records.keys), [target])
                    XCTAssertEqual(snapshot.records[target]?.parentSessionID, parent)
                    XCTAssertEqual(snapshot.records[target]?.runState, .completed)
                    XCTAssertTrue(snapshot.unresolvedSessions.isEmpty)
                    XCTAssertTrue(snapshot.recordsComplete)
                }

                // When Window 1's index finishes, the pre-ready capture fence must invalidate cleanly.
                windows[1].agentModeViewModel.sessionIndexStore.setSessionListCacheReady(true, for: owner1)
                XCTAssertFalse(capture.isCurrent(), "Flipping ownerValidatedSessionListCacheReady must invalidate WindowFence")
            }
        }
    }

    /// Defect #4 (#1877): A retained live session whose sole physical carrier is its matching stashed
    /// tab must not be falsely flagged as a contradictory carrier, while a mismatched tab/workspace
    /// live session must remain contradictory.
    func testRetainedLiveSessionOnMatchingStashedCarrierIsNotMarkedContradictory() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let window = try XCTUnwrap(windows.first)
                let target = UUID(), mismatched = UUID()
                let archivedTab = ComposeTabState(name: "Archived Running", activeAgentSessionID: target)
                let otherArchivedTab = ComposeTabState(name: "Other Archived", activeAgentSessionID: mismatched)
                var workspace = WorkspaceModel(name: "Stashed Live", repoPaths: [], ephemeralFlag: true, composeTabs: [])
                workspace.stashedTabs = [StashedTab(tab: archivedTab), StashedTab(tab: otherArchivedTab)]
                installCarrierWindow(
                    window, workspace: workspace,
                    entries: [
                        target: carrierEntry(target, tabID: archivedTab.id, state: "completed"),
                        mismatched: carrierEntry(mismatched, tabID: otherArchivedTab.id)
                    ],
                    live: (sessionID: target, tabID: archivedTab.id, state: .running)
                )
                // Also install a mismatched live session at a different tabID for `mismatched`.
                let wrongTabSession = AgentModeViewModel.TabSession(tabID: UUID())
                wrongTabSession.installPersistentSessionBinding(
                    .init(tabID: wrongTabSession.tabID, sessionID: mismatched, workspaceID: workspace.id)
                )
                window.agentModeViewModel.test_installLiveSession(wrongTabSession)

                let capture = AgentSessionCarrierResolver.capture(windows: [window], sessionIDs: [target, mismatched])
                XCTAssertFalse(capture.contradictoryCarrierSessionIDs.contains(target))
                XCTAssertFalse(capture.ambiguousSessionIDs.contains(target))
                XCTAssertEqual(capture.uniqueLocations[target]?.tab.id, archivedTab.id)
                XCTAssertNotNil(capture.uniqueLocations[target]?.stashedTabID)

                XCTAssertTrue(capture.contradictoryCarrierSessionIDs.contains(mismatched))
                XCTAssertTrue(capture.ambiguousSessionIDs.contains(mismatched))

                let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { windows }, links: { ([], []) })
                let inventory = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(inventory.records[target]?.isArchived, true)
                XCTAssertEqual(inventory.records[target]?.runState, .running)
                XCTAssertEqual(inventory.unresolvedSessions[mismatched], "ambiguous_binding")

                // A second process-owned writer can exist without a presenting window.
                let competingScope = AgentSessionRuntimeStore.shared.makeScope()
                let competingSession = competingScope.makeSession(tabID: archivedTab.id)
                competingSession.installPersistentSessionBinding(
                    .init(tabID: archivedTab.id, sessionID: target, workspaceID: workspace.id)
                )
                competingScope.installSession(competingSession)
                defer { competingScope.removeAllSessions() }

                let conflicted = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertNil(conflicted.records[target])
                XCTAssertEqual(conflicted.unresolvedSessions[target], "ambiguous_binding")
            }
        }
    }

    /// Defect #4 (#1877): When a canonical window attempts a workspace switch A -> B that suspends
    /// or is refused before host adoption, `AgentSessionCarrierResolver.capture` and
    /// `OpenWindowsDelegationProvenanceSource` must keep Workspace A's live session unique to A
    /// without stamping it with B or marking it contradictory/ambiguous.
    func testCanonicalHostSuspendedAndRefusedSwitchPreservesCarrierAndProvenanceUniqueness() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            struct StubSwitchRefusal: Error {}

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CanonicalCarrierSwitch-\(UUID().uuidString)", isDirectory: true)
            let repoA = directory.appendingPathComponent("repo-a", isDirectory: true)
            let repoB = directory.appendingPathComponent("repo-b", isDirectory: true)
            try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "canonical-carrier-\(UUID().uuidString)", storageDirectory: directory,
                workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
                eventDirectory: directory.appendingPathComponent("events"),
                temporaryDirectory: directory.appendingPathComponent("tmp"),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            addTeardownBlock {
                _ = await runtime.shutdown()
                try? FileManager.default.removeItem(at: directory)
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            addTeardownBlock { @MainActor in
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            }
            let transport = MCPService(
                controller: ServerController(), hostBootstrapOperation: {},
                controllerStartOperation: {}, controllerFullShutdownOperation: {}
            )
            addTeardownBlock { await transport.fullShutdown() }

            let providerResources = AgentRunProviderComposition(
                headless: { _, _ in preconditionFailure("Carrier switch test must not launch headless provider") },
                acp: { _, _ in preconditionFailure("Carrier switch test must not launch ACP provider") },
                controller: { _, _ in preconditionFailure("Carrier switch test must not launch ACP controller") }
            )
            let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
            WindowStatesManager.shared.registerWindowState(window)
            addTeardownBlock { @MainActor in
                let activeHost = window.agentModeViewModel.runtimeHost
                if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                    WindowStatesManager.shared.unregisterWindowState(window)
                    await window.tearDown()
                }
                if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                    _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
                }
            }

            let sessionID = UUID()
            let tabA = ComposeTabState(name: "Host A Session", activeAgentSessionID: sessionID)
            var workspaceA = WorkspaceModel(
                name: "Workspace A", repoPaths: [repoA.path],
                customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
            )
            workspaceA.composeTabs = [tabA]
            workspaceA.activeComposeTabID = tabA.id
            let savedA = AgentSession(
                id: sessionID, workspaceID: workspaceA.id, composeTabID: tabA.id,
                name: tabA.name, items: [AgentChatItemPersist(from: .user("hello", sequenceIndex: 0))]
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(savedA, for: workspaceA)
            let workspaceB = WorkspaceModel(
                name: "Workspace B", repoPaths: [repoB.path],
                customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
            )

            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
            _ = try await authority.create(
                workspaceA, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceA)
            )
            _ = try await authority.create(
                workspaceB, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceB)
            )
            try await AsyncTestWait.waitUntil("project workspaces A and B") {
                window.workspaceManager.workspace(withID: workspaceA.id) != nil
                    && window.workspaceManager.workspace(withID: workspaceB.id) != nil
            }
            let switchedA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "carrierA", silent: true)
            XCTAssertTrue(switchedA.didSwitch)
            let adoptedA = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
            XCTAssertTrue(adoptedA)
            let vm = window.agentModeViewModel
            let hostA = vm.runtimeHost
            let sessionA = await vm.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
            XCTAssertEqual(sessionA.activeAgentSessionID, sessionID)

            // Suspend and then refuse host preparation for Workspace B.
            let enteredPreparation = expectation(description: "entered workspace B host preparation")
            let releasePreparation = AsyncStream<Void>.makeStream()
            let previousPreparation = vm.canonicalWorkspaceHostPreparation
            vm.canonicalWorkspaceHostPreparation = { _, _, _ in
                enteredPreparation.fulfill()
                var release = releasePreparation.stream.makeAsyncIterator()
                _ = await release.next()
                throw StubSwitchRefusal()
            }
            defer {
                releasePreparation.continuation.finish()
                vm.canonicalWorkspaceHostPreparation = previousPreparation
            }

            let switchTask = Task { @MainActor in
                await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "carrierB", silent: true)
            }
            await fulfillment(of: [enteredPreparation], timeout: 3)

            // While switch to B is suspended: capture must not stamp S_A with B or mark contradictory.
            let suspendedCapture = AgentSessionCarrierResolver.capture(windows: [window], sessionIDs: [sessionID])
            XCTAssertFalse(suspendedCapture.contradictoryCarrierSessionIDs.contains(sessionID))
            XCTAssertFalse(suspendedCapture.ambiguousSessionIDs.contains(sessionID))
            XCTAssertFalse(suspendedCapture.claimedWorkspaceIDs[sessionID]?.contains(workspaceB.id) == true)
            let provenanceSource = OpenWindowsDelegationProvenanceSource(windows: { [window] })
            XCTAssertEqual(provenanceSource.resolutionState(for: sessionID), .unique)

            // Release preparation to refuse B: S_A must still stay unique to A, never stamped with B.
            releasePreparation.continuation.finish()
            _ = await switchTask.value
            try await AsyncTestWait.waitUntil("workspace B activation refusal settles") {
                vm.refusedWorkspaceActivationOwner != nil
            }
            XCTAssertNotNil(vm.refusedWorkspaceActivationOwner)

            let refusedCapture = AgentSessionCarrierResolver.capture(windows: [window], sessionIDs: [sessionID])
            XCTAssertFalse(refusedCapture.contradictoryCarrierSessionIDs.contains(sessionID))
            XCTAssertFalse(refusedCapture.ambiguousSessionIDs.contains(sessionID))
            XCTAssertFalse(refusedCapture.claimedWorkspaceIDs[sessionID]?.contains(workspaceB.id) == true)
            XCTAssertEqual(provenanceSource.resolutionState(for: sessionID), .unique)

            if !hostA.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([hostA.beginFinalShutdown()])
            }
        }
    }

    func testLoadedCaptureRetriesWhenAdoptionSettlesWithoutChangingIndexOwner() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                let target = UUID(), parent = UUID()
                let tab = ComposeTabState(name: "Adoption capture", activeAgentSessionID: target)
                let workspace = WorkspaceModel(name: "Adoption", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                var entry = carrierEntry(target, tabID: tab.id)
                entry.parentSessionID = parent
                let window = windows[0]
                installCarrierWindow(window, workspace: workspace, entries: [target: entry])
                let viewModel = window.agentModeViewModel
                let scope = viewModel.runtimeSessionStore
                let owner = try XCTUnwrap(viewModel.sessionIndexStore.sessionIndexOwner)
                scope.setWorkspaceAdoptionPending(true)
                defer { scope.setWorkspaceAdoptionPending(false) }

                var attempts = 0
                let source = LiveAgentSessionInventorySource(
                    scanner: Scanner(), windows: { windows },
                    loadedProjectionCheckpoint: {
                        attempts += 1
                        if attempts == 1 { scope.setWorkspaceAdoptionPending(false) }
                    },
                    links: { ([], []) }
                )
                let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertEqual(viewModel.sessionIndexStore.sessionIndexOwner, owner)
                XCTAssertEqual(viewModel.sessionIndexStore.latestSessionIndexOwner, owner)
                XCTAssertEqual(attempts, 2)
                XCTAssertEqual(snapshot.records[target]?.parentSessionID, parent)
                XCTAssertTrue(snapshot.recordsComplete)
            }
        }
    }

    func testLoadedCaptureRetriesOnceDiscardsInvalidatedRowsAndPropagatesCancellation() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 1) { windows in
                for outcome in ["recover", "exhaust", "cancel", "budget"] {
                    let target = UUID()
                    let tab = ComposeTabState(name: "Invalidated row", activeAgentSessionID: target)
                    var workspace = WorkspaceModel(name: "Capture", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                    installCarrierWindow(windows[0], workspace: workspace, entries: [:])
                    var attempts = 0
                    let clock = ProjectionClock(stopAt: 100)
                    let source = LiveAgentSessionInventorySource(
                        scanner: Scanner(), windows: { windows },
                        loadedProjectionCheckpoint: {
                            attempts += 1
                            if outcome == "cancel" { throw CancellationError() }
                            if outcome == "budget", attempts == 2 {
                                for _ in 0 ..< 100 {
                                    _ = clock.now()
                                }
                            }
                            if attempts == 1 || outcome == "exhaust" {
                                workspace.composeTabs[0].name = "Fresh capture"
                                self.installCarrierWindow(windows[0], workspace: workspace, entries: [:])
                                // Owner generations are the production capture's freshness fence.
                                let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: UInt64(attempts + 1))
                                windows[0].agentModeViewModel.test_installSessionIndexSnapshot(
                                    [:], owner: owner, latestOwner: owner, activeWorkspace: workspace
                                )
                            }
                        }, links: { ([], []) }
                    )
                    do {
                        let snapshot = try await source.snapshot(read: .init(loadedOnly: true, budget: clock.budget()))
                        XCTAssertEqual(outcome, "recover")
                        XCTAssertEqual(snapshot.records[target]?.name, "Fresh capture", "invalidated rows must never escape")
                    } catch let failure as AgentSessionInventoryReadFailure {
                        if outcome == "budget" {
                            XCTAssertEqual(failure, .budgetExceeded, "retry must not replace the invocation’s expired budget")
                        } else {
                            XCTAssertEqual(outcome, "exhaust")
                            XCTAssertEqual(failure, .incomplete(.sessionsChangedDuringRead))
                        }
                    } catch is CancellationError {
                        XCTAssertEqual(outcome, "cancel")
                    }
                    XCTAssertEqual(attempts, outcome == "cancel" ? 1 : 2, "exactly one internal retry, and none for cancellation")
                }
            }
        }
    }

    func testUnresolvedDiagnosticsAreRenderedAndIDsRedactedAcrossInventoryTreeAndLinks() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID(), hidden = UUID(), workspace = UUID()
        let source = LoadedProjectionSource(records: [
            .init(sessionID: caller, name: "Root", workspaceID: workspace, isLoaded: true, lastActivityAt: Date())
        ])
        source.unresolvedSessions = [hidden: "ambiguous_binding"]
        for kind in [DomainDelegationScopeKind.allSessions, .workspace(workspaceID: workspace)] {
            let scope = try grant(runtime: runtime, caller: caller, kind: kind)
            let handler = AgentSessionInventoryOperationHandler(
                source: source, scopeChain: { runtime.scopeChain(from: $0) },
                isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
                isLeaseCurrent: { runtime.isCurrent($0) }
            )
            for operation in [DomainAgentSessionTargetOperation.adminInventory, .adminTree, .adminLinks] {
                let value = try await handler.perform(.init(
                    request: .init(operation: operation, caller: .agentSession(caller)),
                    scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
                ))
                let object = try XCTUnwrap(value.objectValue)
                XCTAssertEqual(object["result"], .string("partial"))
                XCTAssertEqual(object["total_complete"], .bool(false))
                XCTAssertEqual(object["unresolved_session_count"], .int(1))
                let items = try XCTUnwrap(object["unresolved_sessions"]?.arrayValue)
                if kind == .allSessions {
                    XCTAssertEqual(items.first?.objectValue?["session_id"], .string(hidden.uuidString))
                    XCTAssertEqual(items.first?.objectValue?["code"], .string("ambiguous_binding"))
                    XCTAssertNotNil(items.first?.objectValue?["next_step"])
                } else {
                    XCTAssertTrue(items.isEmpty)
                    XCTAssertEqual(object["unresolved_sessions_redacted_count"], .int(1))
                    XCTAssertFalse(String(describing: value).contains(hidden.uuidString))
                }
            }
        }
    }

    func testUnresolvedGrantedTreeRootReturnsPartialInsteadOfAbortingDiscovery() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let scope = try grant(runtime: runtime, caller: caller, kind: .tree(rootSessionID: caller))
        let source = LoadedProjectionSource(records: [])
        source.unresolvedSessions = [caller: "ambiguous_binding"]
        let handler = AgentSessionInventoryOperationHandler(
            source: source, scopeChain: { runtime.scopeChain(from: $0) },
            isScopeCurrent: { runtime.record(id: $0.id)?.generation == $0.generation },
            isLeaseCurrent: { runtime.isCurrent($0) }
        )
        let result = try await handler.perform(.init(
            request: .init(operation: .adminTree, caller: .agentSession(caller)),
            scope: scope, leases: [], bases: [], itemsRequiringControl: [], confirmation: nil
        ))
        XCTAssertEqual(result.objectValue?["result"], .string("partial"))
        XCTAssertEqual(result.objectValue?["tree"], .null)
        XCTAssertEqual(result.objectValue?["unresolved_sessions"]?.arrayValue?.first?.objectValue?["session_id"], .string(caller.uuidString))
    }

    func testLoadedFilterSkipsHistoryButGlobalPredicatesStillRequireIt() async throws {
        var filter = DomainAgentSessionInventoryFilter()
        filter.loaded = true
        let scanner = Scanner()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let read = AgentSessionInventoryRead.scoped(chain: [], filter: filter)
        XCTAssertTrue(read.loadedOnly)
        _ = try await source.snapshot(read: read)
        let scans = await scanner.capturedQueries()
        XCTAssertTrue(scans.isEmpty)
        filter.hasLinks = false
        XCTAssertFalse(AgentSessionInventoryRead.scoped(chain: [], filter: filter).loadedOnly)
        // Loaded rows obtain their creation dates from history, not sidebar carriers.
        filter.hasLinks = nil
        filter.createdBefore = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(AgentSessionInventoryRead.scoped(chain: [], filter: filter).loadedOnly)
        filter.createdBefore = nil
        filter.createdAfter = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(AgentSessionInventoryRead.scoped(chain: [], filter: filter).loadedOnly)
    }

    func testCanonicalCarrierRuntimeJoinPreservesLiveEvidenceAcrossWindowOrders() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            try await withCarrierWindows(count: 3) { windows in
                let target = UUID()
                var tab = ComposeTabState(name: "Canonical carrier", activeAgentSessionID: target)
                tab.lastModified = Date(timeIntervalSince1970: 20)
                let workspace = WorkspaceModel(name: "Shared canonical workspace", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
                typealias Observation = (live: AgentSessionRunState?, fallback: String?)
                let cases: [(String, [Observation], DomainAgentSessionInventoryRunState)] = [
                    ("absent then live", [(nil, nil), (.running, "idle")], .running),
                    ("equal live", [(.running, "idle"), (.running, "idle")], .running),
                    ("different live", [(.running, "idle"), (.idle, "idle")], .unknown),
                    ("different fallback", [(nil, "running"), (nil, "idle")], .unknown),
                    ("live fallback live", [(.running, "idle"), (nil, "idle"), (.idle, "idle")], .unknown),
                    ("conflicting fallback plus live", [(nil, "idle"), (nil, "completed"), (.running, "idle")], .running)
                ]
                for (label, observations, expected) in cases {
                    for (index, observation) in observations.enumerated() {
                        let entries = observation.fallback.map { [target: carrierEntry(target, tabID: tab.id, state: $0)] } ?? [:]
                        installCarrierWindow(
                            windows[index], workspace: workspace, entries: entries,
                            live: observation.live.map { (target, tab.id, $0) }
                        )
                    }
                    let orders = observations.count == 2 ? [[0, 1], [1, 0]] : [
                        [0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]
                    ]
                    for order in orders {
                        let ordered = order.map { windows[$0] }
                        let scanner = Scanner()
                        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { ordered }, links: { ([], []) })
                        let selectors: [Set<UUID>?] = [Set([target]), nil]
                        for ids in selectors {
                            let snapshot = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: ids))
                            XCTAssertEqual(Set(snapshot.records.keys), Set([target]), "\(label) \(order)")
                            XCTAssertEqual(snapshot.records[target]?.runState, expected, "\(label) \(order)")
                            XCTAssertTrue(snapshot.unresolvedSessions.isEmpty, "Run-state disagreement is not a binding conflict")
                        }
                        let result = try await carrierGet(source, sessionID: target, workspaceID: workspace.id)
                        XCTAssertEqual(result["session"]?.objectValue?["state"], .string(expected.rawValue), label)
                        let scans = await scanner.capturedQueries()
                        let direct = await scanner.capturedDirectQueries()
                        XCTAssertTrue(scans.isEmpty && direct.isEmpty)
                    }
                }

                // A shared canonical key cannot reconcile different organization projections.
                var pinnedWorkspace = workspace
                pinnedWorkspace.composeTabs[0].isPinned = true
                let entries = [target: carrierEntry(target, tabID: tab.id)]
                installCarrierWindow(windows[0], workspace: workspace, entries: entries)
                installCarrierWindow(windows[1], workspace: pinnedWorkspace, entries: entries)
                for order in [[0, 1], [1, 0]] {
                    let source = LiveAgentSessionInventorySource(scanner: Scanner(), windows: { order.map { windows[$0] } }, links: { ([], []) })
                    try await assertCarrierReadIncomplete(source, sessionIDs: [target])
                    try await assertCarrierReadIncomplete(source)
                    let result = try await carrierGet(source, sessionID: target, workspaceID: workspace.id)
                    XCTAssertEqual(result["code"], .string("ambiguous_binding"))
                    XCTAssertNil(result["session"])
                }

                // Real history fallback is weaker than exact live evidence too; keep every other
                // projected field identical so this tests evidence precedence, not metadata conflict.
                for window in windows.prefix(2) {
                    installCarrierWindow(window, workspace: workspace, entries: [:])
                }
                installCarrierWindow(windows[1], workspace: workspace, entries: [:], live: (target, tab.id, .running))
                let scanner = Scanner()
                var history = directRecord(id: target, parent: nil, workspace: workspace.id)
                history.savedAt = tab.lastModified
                history.lastRunStateRaw = "failed"
                await scanner.setWorkspaces([.init(
                    workspaceDir: URL(fileURLWithPath: "/tmp/inventory-runtime-evidence"),
                    workspaceName: workspace.name, workspaceID: workspace.id, records: [history],
                    indexReadFailed: false, indexSchemaVersion: nil
                )])
                for order in [[0, 1], [1, 0]] {
                    let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { order.map { windows[$0] } }, links: { ([], []) })
                    let snapshot = try await source.snapshot(read: .init())
                    XCTAssertEqual(snapshot.records[target]?.runState, .running)
                    XCTAssertEqual(snapshot.records[target]?.isLoaded, true)
                }
            }
        }
    }

    func testUnloadedTreeGetAndMixedRenameUseExactPersistedAncestryWithoutGlobalScan() async throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let root = UUID(), loaded = UUID(), unloaded = UUID(), ancestor = UUID(), workspace = UUID()
        let scope = try grant(runtime: runtime, caller: root, kind: .tree(rootSessionID: root))
        let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
        provenance.add(root, parent: nil, workspace: workspace)
        provenance.add(loaded, parent: root, workspace: workspace)
        let scanner = Scanner()
        await scanner.setDirectRecords([
            directRecord(id: unloaded, parent: ancestor, workspace: workspace),
            directRecord(id: ancestor, parent: root, workspace: workspace)
        ])
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
        let frontDoor = AgentSessionAdministrationFrontDoor(
            core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
            projector: projector, inventory: source, liveBoundSession: { _ in root }
        )
        let handler = Handler([.adminGet, .adminRename])
        frontDoor.register(handler)
        guard case let .completed(get) = try await frontDoor.perform(.init(
            operation: .adminGet, caller: .agentSession(root), scopeID: scope.id, targetSessionIDs: [unloaded]
        )) else { return XCTFail("persisted tree member must have a read-shaped unavailable outcome") }
        XCTAssertEqual(get.objectValue?["code"], .string("workspace_not_loaded"))
        XCTAssertNil(get.objectValue?["items"])
        XCTAssertFalse(handler.performed)
        guard case let .completed(rename) = try await frontDoor.perform(.init(
            operation: .adminRename, caller: .agentSession(root), scopeID: scope.id,
            targetSessionIDs: [loaded, unloaded], arguments: ["name": .string("Renamed")]
        )) else { return XCTFail("mixed batch must retain the proven loaded member") }
        XCTAssertTrue(handler.performed)
        XCTAssertEqual(handler.targets, [loaded])
        guard case let .array(items)? = rename.objectValue?["items"] else {
            return XCTFail("mixed mutation must include an unloaded item receipt")
        }
        XCTAssertEqual(items.first?.objectValue?["session_id"], .string(unloaded.uuidString))
        XCTAssertEqual(items.first?.objectValue?["reason"], .string("workspace_not_loaded"))
        let global = await scanner.capturedQueries()
        let exact = await scanner.capturedDirectQueries()
        let budgets = await scanner.capturedBudgets()
        XCTAssertTrue(global.isEmpty)
        XCTAssertEqual(Set(exact), Set([unloaded, ancestor, root]))
        XCTAssertEqual(exact.count, 6)
        XCTAssertTrue(budgets[0] === budgets[1] && budgets[1] === budgets[2])
    }

    func testColdRealScannerUnloadedTreeGetAndMixedRenameReadOnlyTheExactWorkspaceIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-cold-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = UUID(), loaded = UUID(), unloaded = UUID(), ancestor = UUID(), workspace = UUID()
        let selected = directory.appendingPathComponent("Workspaces/Workspace-\(workspace.uuidString)")
        let unrelated = directory.appendingPathComponent("Workspaces/Workspace-\(UUID().uuidString)")
        let records = [
            directRecord(id: unloaded, parent: ancestor, workspace: workspace),
            directRecord(id: ancestor, parent: root, workspace: workspace)
        ]
        for location in [selected, unrelated] {
            let sessions = location.appendingPathComponent("AgentSessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let entries = location == selected ? records : [directRecord(id: UUID(), parent: nil, workspace: UUID())]
            try JSONEncoder().encode(AgentSessionMetadataIndex(entries: entries))
                .write(to: sessions.appendingPathComponent("AgentSessionIndex.json"))
            for entry in entries {
                try JSONEncoder().encode(AgentSession(id: entry.id, name: entry.name))
                    .write(to: sessions.appendingPathComponent(entry.filename))
            }
            try Data("{\"id\":\"\(workspace.uuidString)\",\"name\":\"Cold workspace\"}".utf8)
                .write(to: location.appendingPathComponent("workspace.json"))
        }
        for operation in [DomainAgentSessionTargetOperation.adminGet, .adminRename] {
            // A fresh scanner for each operation: neither receipt may depend on a warm global cache.
            let scanner = HistorySessionScanner(
                applicationSupportRoot: directory, workspaceDirectoryProvider: { _ in [selected, unrelated] }
            )
            let initialEntries = await scanner.indexScanCacheEntryCountForTesting
            XCTAssertEqual(initialEntries, 0)
            let cold = try await scanner.locateSession(sessionID: unloaded, requestBudget: .standalone())
            XCTAssertEqual(cold.location?.workspaceDir, selected)
            XCTAssertNil(cold.location?.record, "real cold lookup intentionally has location but no cached metadata")
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let scope = try grant(runtime: runtime, caller: root, kind: .tree(rootSessionID: root))
            let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            provenance.add(root, parent: nil, workspace: workspace)
            provenance.add(loaded, parent: root, workspace: workspace)
            let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
            let frontDoor = AgentSessionAdministrationFrontDoor(
                core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
                projector: projector, inventory: source, liveBoundSession: { _ in root }
            )
            let handler = Handler([operation])
            frontDoor.register(handler)
            guard case let .completed(value) = try await frontDoor.perform(.init(
                operation: operation, caller: .agentSession(root), scopeID: scope.id,
                targetSessionIDs: operation == .adminGet ? [unloaded] : [loaded, unloaded],
                arguments: operation == .adminGet ? [:] : ["name": .string("Renamed")]
            )) else { return XCTFail("cold persisted ancestry must prove the unloaded tree member") }
            if operation == .adminGet {
                XCTAssertEqual(value.objectValue?["code"], .string("workspace_not_loaded"))
                XCTAssertNil(value.objectValue?["items"])
                XCTAssertFalse(handler.performed)
            } else {
                XCTAssertEqual(handler.targets, [loaded])
                guard case let .array(items)? = value.objectValue?["items"] else { return XCTFail("missing unloaded receipt") }
                XCTAssertEqual(items.first?.objectValue?["session_id"], .string(unloaded.uuidString))
                XCTAssertEqual(items.first?.objectValue?["reason"], .string("workspace_not_loaded"))
            }
            let decoded = await scanner.indexDecodeCountForTesting
            let inspected = await scanner.workspaceInspectionCountForTesting
            let transcripts = await scanner.transcriptDecodeCountForTesting
            XCTAssertEqual(decoded, 1, "unrelated current-schema index must not be decoded")
            XCTAssertEqual(inspected, 1, "exact metadata fallback must not perform a global inventory")
            XCTAssertEqual(transcripts, 0, "provenance needs only the bounded index, not transcript hydration")
        }
    }

    func testColdAndWarmRealWorkspaceScopeResolveLegacyRecordWorkspaceFromExactIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inventory-legacy-workspace-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let caller = UUID(), target = UUID(), workspace = UUID()
        let selected = directory.appendingPathComponent("Workspaces/Workspace-\(workspace.uuidString)")
        let sessions = selected.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let record = directRecord(id: target, parent: nil, workspace: nil)
        try JSONEncoder().encode(AgentSessionMetadataIndex(entries: [record]))
            .write(to: sessions.appendingPathComponent("AgentSessionIndex.json"))
        try JSONEncoder().encode(AgentSession(id: target, name: record.name))
            .write(to: sessions.appendingPathComponent(record.filename))
        try Data("{\"id\":\"\(workspace.uuidString)\",\"name\":\"Legacy placement\"}".utf8)
            .write(to: selected.appendingPathComponent("workspace.json"))
        for warm in [false, true] {
            let scanner = HistorySessionScanner(applicationSupportRoot: directory, workspaceDirectoryProvider: { _ in [selected] })
            if warm {
                _ = try await scanner.scanWorkspaces(matching: selected.lastPathComponent, requestBudget: .standalone())
                let lookup = try await scanner.locateSession(sessionID: target, requestBudget: .standalone())
                XCTAssertNotNil(lookup.location?.record)
                XCTAssertNil(lookup.location?.record?.workspaceID, "warm legacy records still need scanner-owned placement")
            }
            let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let scope = try grant(runtime: runtime, caller: caller, kind: .workspace(workspaceID: workspace))
            let provenance = SessionAdminScopeLifecycleTests.FakeProvenance()
            provenance.add(caller, parent: nil, workspace: workspace)
            let projector = SpawnProvenanceDelegationMembershipProjector(source: provenance)
            let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
            let frontDoor = AgentSessionAdministrationFrontDoor(
                core: AgentSessionAdministrationCore(scopes: runtime, projector: projector), scopes: runtime,
                projector: projector, inventory: source, liveBoundSession: { _ in caller }
            )
            let handler = Handler([.adminGet])
            frontDoor.register(handler)
            guard case let .completed(value) = try await frontDoor.perform(.init(
                operation: .adminGet, caller: .agentSession(caller), scopeID: scope.id, targetSessionIDs: [target]
            )) else { return XCTFail("scanner-owned exact workspace must prove legacy placement, warm=\(warm)") }
            XCTAssertEqual(value.objectValue?["code"], .string("workspace_not_loaded"))
            XCTAssertFalse(handler.performed)
            let decoded = await scanner.indexDecodeCountForTesting
            let hydrated = await scanner.transcriptDecodeCountForTesting
            XCTAssertEqual(decoded, 1)
            XCTAssertEqual(hydrated, 0)
        }
    }

    func testExactAncestryProbePropagatesCancellation() async throws {
        let scanner = Scanner()
        await scanner.setCancellation()
        let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [] }, links: { ([], []) })
        do {
            _ = try await source.snapshot(read: .init(loadedOnly: true, historyTargetIDs: [UUID()]))
            XCTFail("exact provenance cancellation cannot become a missing target")
        } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        let global = await scanner.capturedQueries()
        XCTAssertTrue(global.isEmpty)
    }

    func testOrdinaryInventoryDoesNotTrustSidebarRowsCachedBeforeIndexOwnerInvalidation() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let target = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: target, parentID: nil)
            do {
                let window = fixture.window
                var workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                var tab = try XCTUnwrap(workspace.composeTabs.first)
                tab.activeAgentSessionID = nil
                workspace.composeTabs = [tab]
                let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                window.workspaceManager.workspaces[index] = workspace
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let vm = window.agentModeViewModel
                let oldOwner = try XCTUnwrap(vm.sessionIndexStore.sessionIndexOwner)
                let primed = vm.sidebarSessions(for: workspace.composeTabs)
                XCTAssertTrue(primed.contains { $0.sessionID == target }, "fixture must prime the indexed sidebar row")
                vm.sessionIndexStore.test_installOwnerState(
                    owner: oldOwner,
                    latestOwner: .init(workspaceID: workspace.id, activationEpoch: oldOwner.activationEpoch + 1)
                )
                XCTAssertTrue(vm.test_ownerValidatedSessionIndex.isEmpty)
                let cached = try XCTUnwrap(vm.sidebarSessionRowsCache)
                XCTAssertTrue(cached.rows.contains { $0.sessionID == target }, "fixture retains the previously cached presentation row")
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [window] }, links: { ([], []) })
                let snapshot = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertNil(snapshot.records[target], "cached sidebar identity cannot override absent physical binding and stale index ownership")
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testStaleIndexOwnerCannotSupplyExactOrArchivedFallbackOrPlacementMetadata() async throws {
        try await MCPSharedServerTestLease.shared.withLease { _ in
            let explicit = UUID(), indexedOnly = UUID(), parent = UUID()
            let fixture = try await LoadedWindowFixture.make(activeID: explicit, parentID: parent, stashedID: indexedOnly)
            do {
                let window = fixture.window
                var workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let entries = window.agentModeViewModel.sessionIndex
                XCTAssertNotNil(entries[indexedOnly], "fixture must contain the stale reverse-index candidate")
                // Remove the archived tab's explicit binding: only the stale reverse index can name it.
                var archived = try XCTUnwrap(workspace.stashedTabs.first, "fixture must really contain an archived carrier")
                archived.tab.activeAgentSessionID = nil
                workspace.stashedTabs = [archived]
                let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                window.workspaceManager.workspaces[index] = workspace
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let current = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let vm = window.agentModeViewModel
                let stale = AgentModeViewModel.SessionIndexOwner(workspaceID: current.id, activationEpoch: 1)
                let latest = AgentModeViewModel.SessionIndexOwner(workspaceID: current.id, activationEpoch: 2)
                vm.test_installSessionIndexSnapshot(entries, owner: stale, latestOwner: latest, activeWorkspace: current)
                let scanner = Scanner()
                let source = LiveAgentSessionInventorySource(scanner: scanner, windows: { [window] }, links: { ([], []) })
                let exact = try await source.snapshot(read: .init(loadedOnly: true, sessionIDs: [explicit, indexedOnly]))
                XCTAssertNotNil(exact.records[explicit], "genuine explicit tab bindings survive a stale metadata index")
                XCTAssertNil(exact.records[indexedOnly], "stale index cannot invent an exact tab binding")
                XCTAssertNil(exact.records[explicit]?.parentSessionID)
                XCTAssertNil(exact.records[explicit]?.organizationalParentID)
                XCTAssertFalse(exact.isInTree(explicit, rootSessionID: parent))
                let census = try await source.snapshot(read: .init(loadedOnly: true))
                XCTAssertNil(census.records[indexedOnly], "stale reverse index cannot name archived rows")
                XCTAssertNil(census.records[explicit]?.parentSessionID)
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }
    }

    func testOrdinaryTreeIsBoundedPartialButAbsenceAndEdgePredicatesRequireGlobalHistory() throws {
        let runtime = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
        let caller = UUID()
        let tree = try grant(runtime: runtime, caller: caller, kind: .tree(rootSessionID: caller))
        var filter = DomainAgentSessionInventoryFilter()
        filter.workspaceID = UUID()
        filter.loaded = true
        let treeRead = AgentSessionInventoryRead.scoped(chain: [tree], filter: filter)
        XCTAssertNil(treeRead.workspaceID)
        XCTAssertTrue(treeRead.loadedOnly)
        var orphan = filter
        orphan.orphaned = true
        var links = filter
        links.hasLinks = false
        var role = filter
        role.role = .overseer
        for requiringCensus in [orphan, links, role] {
            let read = AgentSessionInventoryRead.scoped(chain: [tree], filter: requiringCensus)
            XCTAssertNil(read.workspaceID)
            XCTAssertFalse(read.loadedOnly)
        }
    }
}
