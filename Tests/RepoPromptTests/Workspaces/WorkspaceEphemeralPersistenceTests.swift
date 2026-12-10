import Combine
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    @MainActor
    final class WorkspaceEphemeralPersistenceTests: XCTestCase {
        private var originalMCPAutoStart = false
        private var originalStoragePath: String?
        private var storageRoot: URL!
        private var fixtureStorage: WorkspaceFixtureStorage!
        private var managers: [WorkspaceManagerViewModel] = []

        override func setUp() async throws {
            try await super.setUp()
            originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            originalStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("WorkspaceEphemeralPersistenceTests-\(UUID().uuidString)", isDirectory: true)
            storageRoot = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: storageRoot)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            UserDefaults.standard.set(storageRoot.path, forKey: "GlobalCustomStorageURL")
            fixtureStorage = WorkspaceFixtureStorage(root: storageRoot)
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
        }

        override func tearDown() async throws {
            managers.forEach { $0.prepareForWindowClose() }
            managers.removeAll()
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
            await fixtureStorage.remove()
            fixtureStorage = nil
            try? FileManager.default.removeItem(at: storageRoot)
            if let originalStoragePath {
                UserDefaults.standard.set(originalStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
            try await super.tearDown()
        }

        func testPersistedInitializationBuildsLifecycleIndexBeforeAnyModelMutation() throws {
            let sessionID = UUID()
            let sharedTab = ComposeTabState(name: "Shared binding", activeAgentSessionID: sessionID)
            let laterTab = ComposeTabState(name: "Later exact binding", activeAgentSessionID: sessionID)
            var otherBinding = laterTab
            otherBinding.activeAgentSessionID = UUID()
            let first = WorkspaceModel(
                name: "First persisted", repoPaths: [],
                composeTabs: [otherBinding, sharedTab], activeComposeTabID: sharedTab.id
            )
            let second = WorkspaceModel(
                name: "Second persisted", repoPaths: [],
                composeTabs: [laterTab, sharedTab], activeComposeTabID: laterTab.id
            )
            try writeWorkspace(first)
            try writeWorkspace(second)
            try writeLegacyIndex([first, second])

            // Read immediately after the real initializer's direct `workspaces = loaded`, without
            // activation, an await, or any post-init workspace assignment repairing the indexes.
            let manager = makeManager(windowID: -795)
            XCTAssertEqual(manager.workspaces.map(\.id), [first.id, second.id])
            XCTAssertNil(manager.activeWorkspaceID)
            manager.test_lifecycleBindingTabValidationCount = 0
            for tab in first.composeTabs + second.composeTabs {
                let expectedSessionID = try XCTUnwrap(tab.activeAgentSessionID)
                let scan = manager.workspaces.first { workspace in
                    workspace.composeTabs.contains {
                        $0.id == tab.id && $0.activeAgentSessionID == expectedSessionID
                    }
                }
                XCTAssertEqual(manager.agentSessionLifecycleWorkspaceID(
                    tabID: tab.id, sessionID: expectedSessionID
                ), try XCTUnwrap(scan).id)
            }
            XCTAssertEqual(manager.test_lifecycleBindingTabValidationCount, 4)
            XCTAssertNil(manager.agentSessionLifecycleWorkspaceID(tabID: laterTab.id, sessionID: UUID()))
            // Selecting only changes activeWorkspaceID; it never rebuilds metadata indexes.
            // Query before any await or workspaces/tab mutation can repair an initialization gap.
            manager.activeWorkspace = first
            XCTAssertEqual(manager.agentSessionLifecycleTabs(workspaceID: first.id, sessionID: sessionID), [sharedTab])
            manager.activeWorkspace = second
            XCTAssertEqual(manager.agentSessionLifecycleTabs(workspaceID: second.id, sessionID: sessionID), [laterTab, sharedTab])
            XCTAssertEqual(manager.workspaces.map(\.id), [first.id, second.id])
        }

        func testStoredOnlySelectionPublishesOnceWithoutCarrierMaintenanceAndPersists() async throws {
            var tab = ComposeTabState(name: "Stored target", activeAgentSessionID: UUID())
            tab.lastModified = .distantPast
            let seed = WorkspaceModel(dateModified: .distantPast, name: "Stored owner", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
            try writeWorkspace(seed)
            try writeLegacyIndex([seed])
            let manager = makeManager(windowID: -17850)
            await manager.awaitInitialized()
            let before = try XCTUnwrap(manager.workspace(withID: seed.id))
            let originalTab = try XCTUnwrap(before.composeTabs.first)
            let dirty = manager.debugStateVersionForWorkspace(seed.id)
            let revision = manager.selectionRevisionForMCP(workspaceID: seed.id, tabID: tab.id)
            let rebuilds = manager.test_sessionCarrierIndexRebuildCount
            manager.test_sessionCarrierIndexMaintenanceRowsVisited = 0
            var publications = 0
            let subscription = manager.$workspaces.dropFirst().sink { _ in publications += 1 }
            var update = originalTab
            update.selection = StoredSelection(selectedPaths: ["/stored/README.md"])
            XCTAssertTrue(manager.updateComposeTabStoredOnly(update, inWorkspaceID: seed.id))
            let stored = try XCTUnwrap(manager.workspace(withID: seed.id))
            XCTAssertEqual(publications, 1)
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds)
            XCTAssertEqual(manager.test_sessionCarrierIndexMaintenanceRowsVisited, 0)
            XCTAssertGreaterThan(stored.composeTabs[0].lastModified, originalTab.lastModified)
            XCTAssertGreaterThan(stored.dateModified, before.dateModified)
            XCTAssertGreaterThan(manager.debugStateVersionForWorkspace(seed.id), dirty)
            let committedRevision = manager.selectionRevisionForMCP(workspaceID: seed.id, tabID: tab.id)
            XCTAssertGreaterThan(committedRevision, revision)
            XCTAssertEqual(try manager.sessionCarriers(sessionIDs: [XCTUnwrap(tab.activeAgentSessionID)]).map(\.tab), stored.composeTabs)
            // An equal selection/tab is a true no-op, including timestamps, dirty state and revision.
            let storedDirty = manager.debugStateVersionForWorkspace(seed.id)
            XCTAssertTrue(manager.updateComposeTabStoredOnly(stored.composeTabs[0], inWorkspaceID: seed.id))
            XCTAssertEqual(publications, 1)
            XCTAssertEqual(manager.workspace(withID: seed.id), stored)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(seed.id), storedDirty)
            XCTAssertEqual(manager.selectionRevisionForMCP(workspaceID: seed.id, tabID: tab.id), committedRevision)
            subscription.cancel()
            let url = try await manager.saveWorkspaceToFileAsync(stored, preserveDiskRepoPathsIfUnchangedSinceBaseline: false)
            await manager.workspaceDiskWriter.flush(url: url)
            let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: url))
            XCTAssertEqual(disk.composeTabs, stored.composeTabs)
            XCTAssertEqual(disk.dateModified, stored.dateModified)
            XCTAssertEqual(manager.selectionRevisionForMCP(workspaceID: seed.id, tabID: tab.id), committedRevision)
            // A fresh manager restores the changed canonical selection, not a stale UI snapshot.
            let restored = makeManager(windowID: -17851)
            XCTAssertEqual(restored.workspace(withID: seed.id)?.composeTabs, stored.composeTabs)
        }

        func testStoredOnlyIdentityChangeWithEqualSelectionRebuildsAndContentChangeStillWrites() async throws {
            let manager = makeManager(windowID: -17852)
            await manager.awaitInitialized()
            let tab = ComposeTabState(name: "Old identity", activeAgentSessionID: UUID())
            let workspace = WorkspaceModel(name: "Identity owner", repoPaths: [], ephemeralFlag: true, composeTabs: [tab])
            manager.workspaces = [workspace]
            var publications = 0
            let subscription = manager.$workspaces.dropFirst().sink { _ in publications += 1 }
            let rebuilds = manager.test_sessionCarrierIndexRebuildCount
            var update = tab
            update.activeAgentSessionID = UUID()
            XCTAssertTrue(manager.updateComposeTabStoredOnly(update, inWorkspaceID: workspace.id))
            XCTAssertEqual(publications, 1)
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds + 1)
            XCTAssertTrue(try manager.sessionCarriers(sessionIDs: [XCTUnwrap(tab.activeAgentSessionID)]).isEmpty)
            XCTAssertEqual(try manager.sessionCarriers(sessionIDs: [XCTUnwrap(update.activeAgentSessionID)]).map(\.tab.id), [tab.id])
            XCTAssertNil(try manager.agentSessionLifecycleWorkspaceID(tabID: tab.id, sessionID: XCTUnwrap(tab.activeAgentSessionID)))
            XCTAssertEqual(try manager.agentSessionLifecycleWorkspaceID(tabID: tab.id, sessionID: XCTUnwrap(update.activeAgentSessionID)), workspace.id)
            XCTAssertEqual(manager.selectionRevisionForMCP(workspaceID: workspace.id, tabID: tab.id), 0)
            update = try XCTUnwrap(manager.workspaces.first?.composeTabs.first)
            update.promptText = "Content changes also survive an equal selection"
            XCTAssertTrue(manager.updateComposeTabStoredOnly(update, inWorkspaceID: workspace.id))
            XCTAssertEqual(publications, 2)
            XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds + 1)
            XCTAssertEqual(manager.workspaces[0].composeTabs[0].promptText, update.promptText)
            subscription.cancel()
        }

        func testStoredOnlyDuplicateRoutesKeepFirstMatchAndGenericMaintenance() async {
            let manager = makeManager(windowID: -17853)
            await manager.awaitInitialized()
            let tab = ComposeTabState(name: "First", activeAgentSessionID: UUID())
            var duplicateTab = tab
            duplicateTab.name = "Later tab"
            let first = WorkspaceModel(name: "First workspace", repoPaths: [], ephemeralFlag: true, composeTabs: [tab, duplicateTab])
            var duplicateWorkspace = first
            duplicateWorkspace.name = "Later workspace"
            let other = WorkspaceModel(name: "Other workspace", repoPaths: [], ephemeralFlag: true, composeTabs: [duplicateTab])
            for models in [[first, other], [first, duplicateWorkspace]] {
                manager.workspaces = models
                let rebuilds = manager.test_sessionCarrierIndexRebuildCount
                var publications = 0
                let subscription = manager.$workspaces.dropFirst().sink { _ in publications += 1 }
                var update = tab
                update.selection = StoredSelection(selectedPaths: ["/first-match"])
                manager.updateComposeTabStoredOnly(update)
                XCTAssertEqual(publications, 1)
                XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds + 1)
                XCTAssertEqual(manager.workspaces[0].composeTabs[0].selection, update.selection)
                XCTAssertEqual(manager.workspaces[0].composeTabs[1], duplicateTab)
                XCTAssertEqual(manager.workspaces[1], models[1])
                XCTAssertFalse(manager.updateComposeTabStoredOnly(update, inWorkspaceID: UUID()))
                var missingTab = ComposeTabState(name: "Missing")
                missingTab.selection = update.selection
                XCTAssertFalse(manager.updateComposeTabStoredOnly(missingTab, inWorkspaceID: first.id))
                XCTAssertEqual(publications, 1)
                subscription.cancel()
            }
        }

        func testStoredOnlyPeerStressKeepsEqualStaleClosedAndReplacedHostsWriteFree() async {
            let source = makeManager(windowID: -17854)
            await source.awaitInitialized()
            let models = (0 ..< 4).map { workspace in
                WorkspaceModel(
                    name: "Stress \(workspace)", repoPaths: [], ephemeralFlag: true,
                    composeTabs: (0 ..< 250).map { ComposeTabState(name: "Tab \(workspace)-\($0)", activeAgentSessionID: UUID()) }
                )
            }
            let target = models[0].composeTabs[0]
            let identity = WorkspaceSelectionIdentity(workspaceID: models[0].id, tabID: target.id)
            source.workspaces = models
            let windows = (0 ..< 7).map { _ in WindowState(automaticProviderModelDiscoveryEnabled: false) }
            let previousWindows = WindowStatesManager.shared.allWindows
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
                for window in windows {
                    await window.tearDown()
                }
            }
            for window in windows {
                await window.workspaceManager.awaitInitialized()
                window.workspaceManager.workspaces = models
                window.workspaceManager.activeWorkspace = nil
            }
            let peers = Array(windows.prefix(5))
            let unrelated = windows[5]
            unrelated.workspaceManager.workspaces = [WorkspaceModel(name: "Unrelated", repoPaths: [], ephemeralFlag: true)]
            let unrelatedBaseline = unrelated.workspaceManager.workspaces
            let replacement = windows[6]
            WindowStatesManager.shared.allWindows = peers + [unrelated]
            let observed = [source] + windows.map(\.workspaceManager)
            let rebuilds = observed.map(\.test_sessionCarrierIndexRebuildCount)
            var publications = Array(repeating: 0, count: observed.count)
            let subscriptions = observed.enumerated().map { index, manager in
                manager.test_sessionCarrierIndexMaintenanceRowsVisited = 0
                return manager.$workspaces.dropFirst().sink { _ in publications[index] += 1 }
            }
            defer { subscriptions.forEach { $0.cancel() } }
            let selection = StoredSelection(selectedPaths: (0 ..< 500).map { "/stress/File\($0).swift" })
            func propagation(_ selection: StoredSelection) -> MCPSelectionPeerPropagation {
                let registration = source.registerMCPSelectionSourceMutation(for: identity)
                return MCPSelectionPeerPropagation(
                    identity: identity, selection: selection, sourceRevision: registration.sourceRevision,
                    peerHostIDs: registration.peerHostIDs, mirrorToUIIfActive: false
                )
            }
            let first = propagation(selection)
            var update = target
            update.selection = selection
            XCTAssertTrue(source.updateComposeTabStoredOnly(update, inWorkspaceID: identity.workspaceID))
            await source.propagateMCPSelectionToPeerHosts(first)
            XCTAssertEqual(publications, [1, 1, 1, 1, 1, 1, 0, 0])
            for peer in peers {
                XCTAssertEqual(peer.workspaceManager.composeTab(for: identity)?.selection, selection)
                XCTAssertGreaterThan(peer.workspaceManager.committedSelectionRevision(for: identity), 0)
                XCTAssertEqual(Array(peer.workspaceManager.workspaces.dropFirst()), Array(models.dropFirst()))
            }
            // Newer equal propagation still converges, without touching canonical storage.
            await source.propagateMCPSelectionToPeerHosts(propagation(selection))
            XCTAssertEqual(publications, [1, 1, 1, 1, 1, 1, 0, 0])
            let nextSelection = StoredSelection(selectedPaths: selection.selectedPaths + ["/stress/New.swift"])
            let next = propagation(nextSelection)
            // Capture host generations first, then close one and replace another with the same document.
            peers[3].beginClose()
            WindowStatesManager.shared.allWindows = Array(peers.prefix(4)) + [replacement, unrelated]
            let revisions = peers.map { $0.workspaceManager.committedSelectionRevision(for: identity) }
            await source.propagateMCPSelectionToPeerHosts(next)
            await source.propagateMCPSelectionToPeerHosts(first) // Delayed older work cannot roll back peers.
            XCTAssertEqual(publications, [1, 2, 2, 2, 1, 1, 0, 0])
            for (index, peer) in peers.enumerated() {
                XCTAssertEqual(peer.workspaceManager.composeTab(for: identity)?.selection, index < 3 ? nextSelection : selection)
                let revision = peer.workspaceManager.committedSelectionRevision(for: identity)
                if index < 3 { XCTAssertGreaterThan(revision, revisions[index]) }
                else { XCTAssertEqual(revision, revisions[index]) }
            }
            XCTAssertEqual(replacement.workspaceManager.composeTab(for: identity)?.selection, target.selection)
            XCTAssertEqual(observed.map(\.test_sessionCarrierIndexRebuildCount), rebuilds)
            XCTAssertEqual(observed.map(\.test_sessionCarrierIndexMaintenanceRowsVisited), Array(repeating: 0, count: observed.count))
            XCTAssertEqual(unrelated.workspaceManager.workspaces, unrelatedBaseline)
        }

        func testDirectTabSwitchPreservesDraftAndPersistsSelectionWithoutUnrelatedCarrierRebuilds() async throws {
            for unrelatedCount in [0, 4000] {
                var source = ComposeTabState(name: "Source", activeAgentSessionID: UUID())
                source.promptText = "Previously saved source draft"
                var target = ComposeTabState(name: "Target", activeAgentSessionID: UUID())
                target.promptText = "Target draft"
                let seed = WorkspaceModel(
                    dateModified: .distantPast, name: "Direct switch \(unrelatedCount)", repoPaths: [],
                    composeTabs: [source, target], activeComposeTabID: source.id
                )
                try writeWorkspace(seed)
                try writeLegacyIndex([seed])
                let manager = makeManager(windowID: -17840 - unrelatedCount)
                await manager.awaitInitialized()
                let workspace = try XCTUnwrap(manager.workspace(withID: seed.id))
                let unrelated = WorkspaceModel(
                    name: "Unrelated retained carriers", repoPaths: [], ephemeralFlag: true,
                    composeTabs: (0 ..< unrelatedCount).map {
                        ComposeTabState(name: "Unrelated \($0)", activeAgentSessionID: UUID())
                    }
                )
                manager.workspaces.append(unrelated)
                manager.activeWorkspace = workspace
                let prompt = manager.promptViewModel
                prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                prompt.promptText = "Unsaved source draft"
                let dirtyVersion = manager.debugStateVersionForWorkspace(seed.id)
                let rebuilds = manager.test_sessionCarrierIndexRebuildCount
                manager.test_sessionCarrierIndexMaintenanceRowsVisited = 0

                // Exercise the real direct selection and heavy-apply completion. This manager-only
                // fixture intentionally excludes Oracle's separate first-Chat-session creation.
                await prompt.switchComposeTab(target.id)
                let switched = try XCTUnwrap(manager.workspace(withID: seed.id))
                XCTAssertEqual(manager.activeWorkspaceID, seed.id)
                XCTAssertEqual(switched.activeComposeTabID, target.id)
                XCTAssertEqual(prompt.activeComposeTabID, target.id)
                XCTAssertEqual(prompt.promptText, target.promptText)
                XCTAssertEqual(switched.composeTabs.first { $0.id == source.id }?.promptText, "Unsaved source draft")
                XCTAssertGreaterThan(switched.dateModified, workspace.dateModified)
                XCTAssertGreaterThan(manager.debugStateVersionForWorkspace(seed.id), dirtyVersion)
                XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds)
                XCTAssertEqual(manager.test_sessionCarrierIndexMaintenanceRowsVisited, 0)
                XCTAssertEqual(manager.workspace(withID: unrelated.id), unrelated)

                // Join only the save already scheduled by switch completion; do not issue a
                // compensating poll/save. The file is the direct switch's actual durable result.
                await manager.debugDrainScheduledSaves()
                // The scheduled save enqueues physical I/O. Join that existing write without
                // submitting another workspace payload or triggering another UI capture.
                await manager.workspaceDiskWriter.flush(url: workspaceFileURL(for: seed))
                let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: workspaceFileURL(for: seed)))
                XCTAssertEqual(disk.activeComposeTabID, target.id)
                XCTAssertEqual(disk.composeTabs.first { $0.id == source.id }?.promptText, "Unsaved source draft")
                XCTAssertEqual(disk.composeTabs.first { $0.id == target.id }?.promptText, target.promptText)
                XCTAssertGreaterThan(disk.dateModified, workspace.dateModified)
                XCTAssertEqual(manager.test_sessionCarrierIndexRebuildCount, rebuilds)
                XCTAssertEqual(manager.test_sessionCarrierIndexMaintenanceRowsVisited, 0)
                manager.prepareForWindowClose()
            }
        }

        func testDirectTabSwitchDoesNotApplyItsTargetAfterSynchronousWorkspaceSelectionChange() async {
            let source = ComposeTabState(name: "Source")
            var target = ComposeTabState(name: "Target")
            target.promptText = "Target must not reach the newly selected workspace"
            let workspace = WorkspaceModel(
                name: "Original owner", repoPaths: [], ephemeralFlag: true,
                composeTabs: [source, target], activeComposeTabID: source.id
            )
            var replacementTab = ComposeTabState(name: "New owner")
            replacementTab.promptText = "New owner draft"
            let replacement = WorkspaceModel(
                name: "Reentrant owner", repoPaths: [], ephemeralFlag: true,
                composeTabs: [replacementTab], activeComposeTabID: replacementTab.id
            )
            let manager = makeManager(windowID: -17839)
            await manager.awaitInitialized()
            manager.workspaces = [workspace, replacement]
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
            var interrupted = false
            let subscription = manager.$workspaces.sink { models in
                guard !interrupted,
                      models.first(where: { $0.id == workspace.id })?.activeComposeTabID == target.id
                else { return }
                interrupted = true
                manager.activeWorkspace = replacement
                prompt.loadComposeTabsFromWorkspace(replacement, syncPromptText: true)
            }
            defer { subscription.cancel() }
            await prompt.switchComposeTab(target.id)
            XCTAssertTrue(interrupted)
            XCTAssertEqual(manager.activeWorkspaceID, replacement.id)
            XCTAssertEqual(prompt.activeComposeTabID, replacementTab.id)
            XCTAssertEqual(prompt.promptText, replacementTab.promptText)
            XCTAssertFalse(prompt.isSwitchingComposeTab)
            XCTAssertEqual(manager.workspace(withID: replacement.id), replacement)
        }

        func testRefusedDirectTabSwitchPreservesAnOlderApplyAndDoesNotSelectARemovedTarget() async throws {
            for reselectFirst in [false, true] {
                let source = ComposeTabState(name: "Source")
                let first = ComposeTabState(name: "First target")
                let removed = ComposeTabState(name: "Removed second target")
                let workspace = WorkspaceModel(
                    name: "Interrupted switch owner", repoPaths: [], ephemeralFlag: true,
                    composeTabs: [source, first, removed], activeComposeTabID: source.id
                )
                let manager = makeManager(windowID: reselectFirst ? -17837 : -17838)
                await manager.awaitInitialized()
                manager.workspaces = [workspace]
                manager.activeWorkspace = workspace
                let prompt = manager.promptViewModel
                prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let entered = expectation(description: "older switch reached its actual fast-apply boundary")
                let gate = WorkspaceDeleteSuspensionGate()
                manager.setComposeTabFastStateDidApplyHandlerForTesting { tabID in
                    guard tabID == first.id else { return }
                    entered.fulfill()
                    await gate.wait()
                }
                let removedID = reselectFirst ? first.id : removed.id
                let olderSwitch = Task { await prompt.switchComposeTab(first.id) }
                do {
                    try await awaitSaveCheckpoint(entered)
                    XCTAssertTrue(prompt.isSwitchingComposeTab)
                    let token = NotificationCenter.default.addObserver(forName: .willSwitchComposeTab, object: nil, queue: nil) { notification in
                        MainActor.assumeIsolated {
                            guard notification.userInfo?["windowID"] as? Int == prompt.windowID,
                                  let current = manager.composeTabCarrierWorkspace(workspaceID: workspace.id)
                            else { return }
                            _ = manager.replaceComposeTabCarriers(
                                workspaceID: workspace.id,
                                composeTabs: current.workspace.composeTabs.filter { $0.id != removedID },
                                stashedTabs: current.workspace.stashedTabs
                            )
                        }
                    }
                    defer { NotificationCenter.default.removeObserver(token) }
                    await prompt.switchComposeTab(removedID)
                    XCTAssertFalse(try XCTUnwrap(manager.workspace(withID: workspace.id)).composeTabs.contains { $0.id == removedID })
                    XCTAssertEqual(manager.workspace(withID: workspace.id)?.activeComposeTabID, first.id)
                    XCTAssertEqual(prompt.activeComposeTabID, first.id)
                    XCTAssertTrue(prompt.isSwitchingComposeTab, "the older switch still owns an in-flight apply")
                    manager.setComposeTabFastStateDidApplyHandlerForTesting(nil)
                    await gate.open()
                    await olderSwitch.value
                    XCTAssertFalse(prompt.isSwitchingComposeTab)
                } catch {
                    manager.setComposeTabFastStateDidApplyHandlerForTesting(nil)
                    await gate.open()
                    await olderSwitch.value
                    throw error
                }
            }
        }

        func testLibraryRecencyIgnoresBackgroundSavesAndGroupsTemporaryWork() throws {
            let recent = WorkspaceModel(dateModified: .distantPast, name: "Recent project", repoPaths: ["/projects/recent"], lastUsed: Date(timeIntervalSince1970: 200))
            let background = WorkspaceModel(dateModified: .distantFuture, name: "Background save", repoPaths: ["/projects/background"], lastUsed: Date(timeIntervalSince1970: 100))
            let automation = WorkspaceModel(name: "Agent review", repoPaths: ["/projects/recent"], isSavedWorkspace: false)
            let scratch = WorkspaceModel(name: "Old scratch", repoPaths: ["/tmp/review-checkout"])
            let deliberatelySaved = WorkspaceModel(name: "Saved scratch", repoPaths: ["/tmp/my-project"], lastUsed: .distantPast, isSavedWorkspace: true)
            let workspaces = [background, automation, scratch, deliberatelySaved, recent]
            XCTAssertEqual(WorkspaceMenuPolicy.items(in: workspaces).map(\.id), [recent.id, background.id, deliberatelySaved.id])
            let allItems = WorkspaceMenuPolicy.items(in: workspaces, query: .init(includeTemporary: true))
            XCTAssertEqual(Set(allItems.map(\.id)), Set(workspaces.map(\.id)))
            let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: JSONEncoder().encode(deliberatelySaved))
            XCTAssertEqual(decoded.isSavedWorkspace, true)
            XCTAssertFalse(decoded.isTemporaryWorkspace)
            XCTAssertNil(scratch.isSavedWorkspace, "Legacy grouping must not rewrite provenance")
        }

        func testLegacyLastUsedDecodeUsesPersistedModificationDateDeterministically() throws {
            let workspaceID = UUID()
            var object: [String: Any] = [
                "id": workspaceID.uuidString,
                "name": "Legacy",
                "repoPaths": [],
                "dateModified": 0
            ]

            var decoded = try decodeWorkspace(object)
            XCTAssertEqual(decoded.lastUsed, Date(timeIntervalSinceReferenceDate: 0))

            object["dateModified"] = 1
            object["lastUsed"] = true
            decoded = try decodeWorkspace(object)
            XCTAssertEqual(decoded.lastUsed, Date(timeIntervalSinceReferenceDate: 1))

            object["lastUsed"] = 0
            decoded = try decodeWorkspace(object)
            XCTAssertEqual(decoded.lastUsed, Date(timeIntervalSinceReferenceDate: 0))

            object["dateModified"] = "invalid"
            object["lastUsed"] = "invalid"
            decoded = try decodeWorkspace(object)
            XCTAssertEqual(decoded.lastUsed, .distantPast)
        }

        private func decodeWorkspace(_ object: [String: Any]) throws -> WorkspaceModel {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return try JSONDecoder().decode(WorkspaceModel.self, from: data)
        }

        func testNewWorkspaceWaitsForItsOwnSaveWithoutBlockingOtherOpens() async throws {
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-creation-ordering-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }
            let manager = makeManager(
                windowID: -796,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -796)
            )
            await manager.awaitInitialized()
            let savePrepared = expectation(description: "creation save prepared")
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                savePrepared.fulfill()
                await gate.wait()
            }
            let created = manager.createWorkspace(name: "New saved project", repoPaths: [])
            await fulfillment(of: [savePrepared], timeout: 3)
            let opening = Task { await manager.switchWorkspace(to: created, saveState: false) }
            await Task.yield()
            XCTAssertFalse(manager.isSwitchingWorkspace, "A pending creation must not own the window's switch")
            let temporary = manager.createEphemeralWorkspace(name: "Other workspace", repoPaths: [])
            let otherOpen = await manager.switchWorkspace(to: temporary, saveState: false)
            XCTAssertTrue(otherOpen.didSwitch)
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            await gate.open()
            let opened = await opening.value
            XCTAssertTrue(opened.didSwitch)
            XCTAssertTrue(FileManager.default.fileExists(atPath: manager.workspaceFileURL(for: created).path))
        }

        func testWorkspaceColorPersistsNotifiesAndReloadsInAnotherWindow() async throws {
            let workspace = WorkspaceModel(name: "Colored project", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let writer = makeManager(windowID: -801)
            let reader = makeManager(windowID: -802)
            await writer.awaitInitialized()
            await reader.awaitInitialized()
            let url = writer.workspaceFileURL(for: workspace)
            /// The writer flushes before notifying, so the notice must find the colour on disk.
            func diskColor() -> String? {
                (try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["color"] as? String
            }

            let notified = expectation(forNotification: .workspaceListDidChange, object: nil) { notification in
                notification.userInfo?["managerID"] is UUID && diskColor() == "teal"
            }
            notified.assertForOverFulfill = false
            let readerAdopted = expectation(description: "another window reloads the colour from disk")
            readerAdopted.assertForOverFulfill = false
            let subscription = reader.$workspaces.sink { workspaces in
                if workspaces.first(where: { $0.id == workspace.id })?.color == "teal" {
                    readerAdopted.fulfill()
                }
            }
            try writer.setWorkspaceColor(XCTUnwrap(writer.workspace(withID: workspace.id)), color: .teal)
            XCTAssertEqual(writer.workspace(withID: workspace.id)?.workspaceColor, .teal, "optimistic in-memory update")
            await fulfillment(of: [notified, readerAdopted], timeout: 10)
            subscription.cancel()
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: url)).color, "teal")

            let cleared = expectation(forNotification: .workspaceListDidChange, object: nil) { _ in
                diskColor() == nil
            }
            cleared.assertForOverFulfill = false
            try writer.setWorkspaceColor(XCTUnwrap(writer.workspace(withID: workspace.id)), color: nil)
            await fulfillment(of: [cleared], timeout: 10)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertNil(object["color"], "None removes the key instead of writing an empty value")
        }

        /// A row action retained from before its workspace became a consolidated recovery copy is
        /// judged against the current record: it changes nothing and queues no save.
        func testRetainedColorActionRejectsWorkspaceThatBecameRecoveryCopy() async throws {
            let workspace = WorkspaceModel(name: "Recovered project", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -803)
            await manager.awaitInitialized()
            let retained = try XCTUnwrap(manager.workspace(withID: workspace.id))
            XCTAssertNil(retained.consolidatedIntoWorkspaceID)
            let index = try XCTUnwrap(manager.workspaces.firstIndex(where: { $0.id == workspace.id }))
            manager.workspaces[index].consolidatedIntoWorkspaceID = UUID()
            let reclassified = try XCTUnwrap(manager.workspace(withID: workspace.id))

            manager.setWorkspaceColor(retained, color: .teal)
            manager.setWorkspaceColor(retained, color: nil)

            XCTAssertEqual(manager.workspace(withID: workspace.id), reclassified, "no in-memory mutation")
            XCTAssertFalse(manager.hasPendingWorkspaceColorIntentForTesting(workspaceID: workspace.id), "no save queued")
            let url = manager.workspaceFileURL(for: workspace)
            await WorkspaceDiskWriterComposition.processWriter.flush(url: url)
            XCTAssertNil(try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: url)).color)
        }

        /// Reclassification after admission but before the queued save runs: the save task sees a
        /// recovery copy, writes nothing, and still retires its intent.
        func testColorSaveQueuedBeforeReclassificationIsNotSaved() async throws {
            let workspace = WorkspaceModel(name: "Reclassified project", repoPaths: [])
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -804)
            await manager.awaitInitialized()
            let url = manager.workspaceFileURL(for: workspace)

            // Both steps run without suspending, so the queued main-actor save cannot start between them.
            try manager.setWorkspaceColor(XCTUnwrap(manager.workspace(withID: workspace.id)), color: .teal)
            XCTAssertTrue(manager.hasPendingWorkspaceColorIntentForTesting(workspaceID: workspace.id), "admitted")
            let index = try XCTUnwrap(manager.workspaces.firstIndex(where: { $0.id == workspace.id }))
            manager.workspaces[index].consolidatedIntoWorkspaceID = UUID()

            let deadline = Date().addingTimeInterval(5)
            while manager.hasPendingWorkspaceColorIntentForTesting(workspaceID: workspace.id), Date() < deadline {
                await Task.yield()
            }
            XCTAssertFalse(
                manager.hasPendingWorkspaceColorIntentForTesting(workspaceID: workspace.id),
                "the rejected save still retires its intent"
            )
            await WorkspaceDiskWriterComposition.processWriter.flush(url: url)
            XCTAssertNil(
                try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: url)).color,
                "a recovery copy's colour is never saved"
            )
        }

        func testExplicitLibraryChoicePersistsAcrossReload() async throws {
            let workspace = WorkspaceModel(name: "Automation project", repoPaths: [], isSavedWorkspace: false)
            try writeWorkspace(workspace)
            try writeLegacyIndex([workspace])
            let manager = makeManager(windowID: -798)
            await manager.awaitInitialized()
            await manager.setWorkspaceLibraryMembership(workspace, saved: true)
            let url = manager.workspaceFileURL(for: workspace)
            await WorkspaceDiskWriterComposition.processWriter.flush(url: url)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.isSavedWorkspace, true)
            XCTAssertFalse(saved.isTemporaryWorkspace)
        }

        func testEphemeralActivationAndTeardownCreatesNoWorkspaceStorage() async throws {
            let window = WindowState(automaticProviderModelDiscoveryEnabled: false)
            addTeardownBlock { @MainActor in
                if !window.isClosing { await window.tearDown() }
            }
            await window.workspaceManager.awaitInitialized()
            await window.workspaceManager.awaitInitialWorkspaceActivationCompletion()
            await window.workspaceManager.debugDrainScheduledSaves()
            let before = try Set(FileManager.default.contentsOfDirectory(atPath: storageRoot.path))
            let workspace = fixtureStorage.isolate(window.workspaceManager.createEphemeralWorkspace(
                name: "Ephemeral storage regression", repoPaths: []
            ), in: window.workspaceManager)
            let scratch = window.workspaceManager.workspaceDirectory(for: workspace)
            let result = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
            XCTAssertTrue(result.didSwitch)
            let agentRows = try await AgentSessionDataService.shared.sidebarStreamMetadataRecords(for: workspace)
            let chatRows = try await ChatDataService().listChatSessions(for: workspace)
            XCTAssertTrue(agentRows.isEmpty)
            XCTAssertTrue(chatRows.isEmpty)
            window.beginClose()
            await window.tearDown()
            await window.workspaceManager.debugDrainScheduledSaves()
            let after = try Set(FileManager.default.contentsOfDirectory(atPath: storageRoot.path))
            XCTAssertEqual(after, before, "Activation/teardown must not add any profile workspace folder")
            // Activation can legitimately capture git data in scratch. History reads must still
            // be non-creating, and none of those transient artifacts may reach the profile root.
            for component in ["AgentSessions", "Chats", "workspace.json"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent(component).path))
            }
        }

        func testEphemeralSessionSidecarsStayTemporaryAndReadableAcrossProjections() async throws {
            let workspace = fixtureStorage.isolate(WorkspaceModel(
                name: "Ephemeral with real history", repoPaths: [], ephemeralFlag: true
            ))
            let scratch = WorkspaceEphemeralStorage.directory(for: workspace.id)
            let agent = AgentSession(workspaceID: workspace.id, name: "Agent scratch", autoEditEnabled: false)
            let agents = AgentSessionDataService.shared
            let chatService = ChatDataService()
            let emptyAgents = try await agents.sidebarStreamMetadataRecords(for: workspace)
            let emptyChats = try await chatService.listChatSessions(for: workspace)
            XCTAssertTrue(emptyAgents.isEmpty)
            XCTAssertTrue(emptyChats.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path), "History reads alone must not create scratch")
            let agentURL = try await agents.saveAgentSession(agent, for: workspace)
            let chat = ChatSession(name: "Chat scratch", messages: [])
            let chatURL = try await chatService.saveChatSession(chat, for: workspace)
            XCTAssertEqual(agentURL.deletingLastPathComponent().deletingLastPathComponent(), scratch)
            XCTAssertEqual(chatURL.deletingLastPathComponent().deletingLastPathComponent(), scratch)
            XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(workspace.customStoragePath).path))
            XCTAssertTrue(scratch.resolvingSymlinksInPath().pathComponents.starts(
                with: FileManager.default.temporaryDirectory.resolvingSymlinksInPath().pathComponents
            ))

            // A separately constructed same-ID projection and a rename must retain in-process history.
            let projection = WorkspaceModel(id: workspace.id, name: "Renamed", repoPaths: [], ephemeralFlag: true)
            let restored = try await agents.loadAgentSession(id: agent.id, for: projection)
            let chats = try await chatService.listChatSessions(for: projection)
            let restoredChat = try await chatService.loadChatSession(from: chatURL)
            XCTAssertEqual(restored?.id, agent.id)
            XCTAssertEqual(
                chats.map { $0.resolvingSymlinksInPath().standardizedFileURL },
                [chatURL.resolvingSymlinksInPath().standardizedFileURL]
            )
            XCTAssertEqual(restoredChat.id, chat.id)
            await fixtureStorage.remove()
            XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        }

        func testEmptyDurableHistoryReadsAndDeletesDoNotCreateSidecars() async throws {
            let workspace = fixtureStorage.isolate(WorkspaceModel(name: "No saved history", repoPaths: []))
            let directory = try XCTUnwrap(workspace.customStoragePath)
            let agents = AgentSessionDataService.shared
            let files = try await agents.listAgentSessions(for: workspace)
            let rows = try await agents.indexedAgentSessionMetadataRecords(for: workspace)
            let sidebarRows = try await agents.sidebarStreamMetadataRecords(for: workspace)
            let fastRows = try await agents.fastMetadataRecordsIfAvailable(for: workspace)
            let missing = try await agents.loadAgentSession(id: UUID(), for: workspace)
            let chats = try await ChatDataService().listChatSessions(for: workspace)
            let missingSessionID = UUID()
            try await agents.deleteAgentSession(id: missingSessionID, for: workspace)
            let tombstones = await agents.deletedSessionFileURLs
            XCTAssertTrue(
                tombstones.contains(
                    directory
                        .appendingPathComponent("AgentSessions")
                        .appendingPathComponent("AgentSession-\(missingSessionID.uuidString).json").standardizedFileURL
                ),
                "Absent-file deletion must still fence a concurrent first save"
            )
            let failures = await agents.deleteAgentSessions(forComposeTabIDs: [UUID()], for: workspace)
            XCTAssertTrue(files.isEmpty)
            XCTAssertTrue(rows.isEmpty)
            XCTAssertTrue(sidebarRows.isEmpty)
            XCTAssertNil(fastRows)
            XCTAssertNil(missing)
            XCTAssertTrue(chats.isEmpty)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }

        func testExplicitSaveAPIsRejectEphemeralWorkspaceWithoutSideEffects() async throws {
            let manager = makeManager(windowID: -772)
            await manager.awaitInitialized()
            let workspace = manager.createEphemeralWorkspace(
                name: "Explicit Save Rejection",
                repoPaths: []
            )
            let workspaceFile = manager.workspaceFileURL(for: workspace)
            let alternateRoot = storageRoot.appendingPathComponent(
                "ExplicitSaveAlternateRoot",
                isDirectory: true
            )

            do {
                _ = try await manager.saveWorkspaceToFileAsync(workspace)
                XCTFail("Explicit async save must reject an ephemeral workspace")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Ephemeral workspaces cannot be persisted.")
            }
            do {
                _ = try await manager.saveWorkspaceToFileAsync(
                    workspace,
                    baseRoot: alternateRoot
                )
                XCTFail("Explicit base-root save must reject an ephemeral workspace")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Ephemeral workspaces cannot be persisted.")
            }
            XCTAssertThrowsError(try manager.saveWorkspaceToFile(workspace)) { error in
                XCTAssertEqual(error.localizedDescription, "Ephemeral workspaces cannot be persisted.")
            }

            XCTAssertFalse(FileManager.default.fileExists(atPath: workspaceFile.path))
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: workspaceFile.deletingLastPathComponent().path)
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: alternateRoot.path))
        }

        func testBulkAndSingleDeleteRemoveLocalEphemeralWorkspacesMissingFromRuntimeCatalog() async throws {
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "local-ephemeral-bulk-delete-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let manager = makeManager(
                windowID: -773,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -773
                )
            )
            await manager.awaitInitialized()
            let bulkWorkspace = manager.createEphemeralWorkspace(
                name: "Bulk Temporary Workspace",
                repoPaths: []
            )
            let singleWorkspace = manager.createEphemeralWorkspace(
                name: "Single Temporary Workspace",
                repoPaths: []
            )

            func materializeLocalArtifacts(for workspace: WorkspaceModel) throws -> URL {
                // Git data is a sidecar, not a legacy workspace document. Keep this fixture
                // on the production sidecar path even for an ephemeral document identity.
                let directory = manager.workspaceDirectory(for: workspace)
                let gitData = directory.appendingPathComponent("_git_data", isDirectory: true)
                try FileManager.default.createDirectory(at: gitData, withIntermediateDirectories: true)
                try Data("artifact".utf8).write(to: gitData.appendingPathComponent("marker"))
                return directory
            }

            let bulkDirectory = try materializeLocalArtifacts(for: bulkWorkspace)
            let singleDirectory = try materializeLocalArtifacts(for: singleWorkspace)
            let before = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(before.workspaces.contains {
                $0.document.workspaceID == bulkWorkspace.id
                    || $0.document.workspaceID == singleWorkspace.id
            })

            let result = await manager.deleteWorkspacesAsync(workspaceIDs: [bulkWorkspace.id])

            XCTAssertEqual(result.deletedWorkspaceIDs, [bulkWorkspace.id])
            XCTAssertTrue(result.alreadyAbsentWorkspaceIDs.isEmpty)
            XCTAssertTrue(result.skippedReasonsByWorkspaceID.isEmpty)
            XCTAssertTrue(result.failedReasonsByWorkspaceID.isEmpty)
            XCTAssertNil(manager.workspace(withID: bulkWorkspace.id))
            XCTAssertNotNil(manager.workspace(withID: singleWorkspace.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: bulkDirectory.path))

            let singleDeleted = await manager.deleteWorkspaceAsync(singleWorkspace)
            XCTAssertTrue(singleDeleted)
            XCTAssertNil(manager.workspace(withID: singleWorkspace.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: singleDirectory.path))

            let after = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(after.workspaces.contains {
                $0.document.workspaceID == bulkWorkspace.id
                    || $0.document.workspaceID == singleWorkspace.id
            })
        }

        func testAuthorityProjectionPreservesActiveLocalEphemeralWorkspace() async {
            let manager = makeManager(windowID: -771)
            await manager.awaitInitialized()
            let persistedProjection = manager.workspaces.filter { !$0.isEphemeral }
            let ephemeral = manager.createEphemeralWorkspace(
                name: "Temporary Projection",
                repoPaths: []
            )
            let switchResult = await manager.switchWorkspace(to: ephemeral, saveState: false)
            XCTAssertTrue(switchResult.didSwitch)

            manager.applyDomainWorkspaceProjection(
                persistedProjection,
                fileURLsByWorkspaceID: [:],
                revisionsByWorkspaceID: [:],
                digestsByWorkspaceID: [:],
                healthByWorkspaceID: [:],
                catalogRevision: 1,
                preferredActiveWorkspaceID: ephemeral.id,
                publicationSequence: 1
            )

            XCTAssertEqual(manager.activeWorkspaceID, ephemeral.id)
            XCTAssertEqual(manager.workspace(withID: ephemeral.id)?.name, ephemeral.name)
            XCTAssertTrue(manager.workspace(withID: ephemeral.id)?.isEphemeral == true)
        }

        func testIndexedPersistedEphemeralWorkspaceIsExcludedWithoutDeletingLegacyFiles() async throws {
            let workspace = WorkspaceModel(
                name: "Legacy Temporary",
                repoPaths: ["/tmp/legacy-ephemeral"],
                ephemeralFlag: true
            )
            let directory = storageRoot.appendingPathComponent(
                DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                isDirectory: true
            )
            let workspaceFile = directory.appendingPathComponent("workspace.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(workspace).write(to: workspaceFile, options: .atomic)
            let indexURL = storageRoot.appendingPathComponent("workspacesIndex.json")
            try JSONEncoder().encode([
                WorkspaceIndexEntry(
                    id: workspace.id,
                    name: workspace.name,
                    customStoragePath: nil,
                    isSystemWorkspace: false,
                    isHiddenInMenus: false
                )
            ]).write(to: indexURL, options: .atomic)

            let manager = makeManager(windowID: -762)
            await manager.awaitInitialized()

            XCTAssertFalse(manager.workspaces.contains { $0.id == workspace.id })
            let legacySnapshot = await manager.loadWorkspaceSnapshotFromDisk()
            XCTAssertFalse(legacySnapshot.contains { $0.id == workspace.id })
            XCTAssertTrue(FileManager.default.fileExists(atPath: workspaceFile.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        }

        func testExplicitDeleteAllowsSavedSessionReferencesAndPinnedTabs() async throws {
            let pinnedWorkspace = WorkspaceModel(
                name: "Pinned Agent Workspace",
                repoPaths: [storageRoot.appendingPathComponent("pinned-repo").path],
                stashedTabs: [
                    StashedTab(tab: ComposeTabState(name: "Pinned", isPinned: true, activeAgentSessionID: UUID()))
                ]
            )
            try writeWorkspace(pinnedWorkspace)
            try writeLegacyIndex([pinnedWorkspace])

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-single-delete-protection-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let manager = makeManager(
                windowID: -767,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -767
                )
            )
            await manager.awaitInitialized()

            let didDelete = await manager.deleteWorkspaceAsync(pinnedWorkspace)
            XCTAssertTrue(didDelete)
            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(authoritativeAfter.workspaces.contains {
                $0.document.workspaceID == pinnedWorkspace.id
            })
        }

        func testConfirmedDeleteClosesAnOpenWorkspaceAndKeepsProjectFiles() async throws {
            let pinnedWorkspace = WorkspaceModel(
                name: "Pinned Agent Workspace",
                repoPaths: [storageRoot.appendingPathComponent("pinned-repo").path],
                stashedTabs: [
                    StashedTab(tab: ComposeTabState(name: "Pinned", isPinned: true, activeAgentSessionID: UUID()))
                ]
            )
            let projectURL = URL(fileURLWithPath: pinnedWorkspace.repoPaths[0])
            try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
            let projectFile = projectURL.appendingPathComponent("keep.txt")
            try Data("user project".utf8).write(to: projectFile)
            try writeWorkspace(pinnedWorkspace)
            try writeLegacyIndex([pinnedWorkspace])

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-single-delete-protection-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let manager = makeManager(
                windowID: -767,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -767
                )
            )
            await manager.awaitInitialized()

            let activation = await manager.switchWorkspace(to: pinnedWorkspace, saveState: false)
            XCTAssertTrue(activation.didSwitch)
            let sessions = DeletionSessionProvider()
            manager.registerSwitchSessionProvider(sessions)
            let pendingSaveURL = manager.workspaceFileURL(for: pinnedWorkspace)
            manager.setWorkspaceDeleteWillExecuteHandlerForTesting { workspaceID in
                guard workspaceID == pinnedWorkspace.id else { return }
                var finalSave = pinnedWorkspace
                finalSave.name = "Final background save"
                let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -767)
                do {
                    let saved = try await client.replaceWorking(
                        finalSave,
                        fileURL: pendingSaveURL,
                        expectedWorkspaceRevision: nil
                    )
                    XCTAssertEqual(saved.disposition, .applied)
                } catch {
                    XCTFail("Could not publish the pending workspace save: \(error)")
                }
            }
            let deletion = await manager.deleteWorkspacesAsync(
                workspaceIDs: [pinnedWorkspace.id], closeOpenWorkspaces: true
            )
            manager.setWorkspaceDeleteWillExecuteHandlerForTesting(nil)
            XCTAssertEqual(deletion.deletedWorkspaceIDs, [pinnedWorkspace.id], "\(deletion)")
            XCTAssertTrue(manager.activeWorkspace?.isSystemWorkspace == true)
            XCTAssertTrue(sessions.wasCancelled)
            XCTAssertFalse(manager.hasPendingSwitchConfirmation)
            XCTAssertEqual(try String(contentsOf: projectFile, encoding: .utf8), "user project")
            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(authoritativeAfter.workspaces.contains {
                $0.document.workspaceID == pinnedWorkspace.id
            })
        }

        func testConfirmedDeleteBoundsPendingWorkspaceCreationAndReleasesLease() async throws {
            let runtime = try await makeRuntime(profileIdentifier: "workspace-delete-creation-timeout")
            defer { Task { _ = await runtime.shutdown() } }

            // The gate makes the first deletion time out regardless of machine load.
            // The same coordinator must then have enough time for a real confirmed retry.
            let coordinator = WorkspaceActivityCoordinator(confirmedDeletionTimeout: .seconds(2))
            let manager = makeManager(
                windowID: -764,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -764
                ),
                workspaceActivityCoordinator: coordinator
            )
            await manager.awaitInitialized()

            let created = manager.createWorkspace(name: "Pending deletion", repoPaths: [])
            let createdID = created.id
            let savePrepared = expectation(description: "creation save prepared")
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, _ in
                guard workspaceID == createdID else { return }
                savePrepared.fulfill()
                await gate.wait()
            }
            await fulfillment(of: [savePrepared], timeout: 2)

            let deletionFinished = expectation(description: "confirmed deletion returns after timeout")
            let deletionTask = Task {
                defer { deletionFinished.fulfill() }
                return await manager.deleteWorkspacesAsync(
                    workspaceIDs: [created.id],
                    closeOpenWorkspaces: true
                )
            }
            await fulfillment(of: [deletionFinished], timeout: 4)
            await gate.open()
            let deletion = await deletionTask.value
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)

            XCTAssertTrue(deletion.deletedWorkspaceIDs.isEmpty, "A timed-out creation must not be deleted")
            XCTAssertTrue(
                deletion.skippedReasonsByWorkspaceID[created.id]?.contains("timeout") == true,
                "Expected a bounded deletion failure, got \(deletion)"
            )

            await manager.finishWorkspaceCreation(workspaceIDs: [created.id])
            let authoritativeAfterCreation = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(authoritativeAfterCreation.workspaces.contains {
                $0.document.workspaceID == created.id
            })
            let retry = await manager.deleteWorkspacesAsync(
                workspaceIDs: [created.id],
                closeOpenWorkspaces: true
            )
            XCTAssertEqual(retry.deletedWorkspaceIDs, [created.id], "The timed-out claim must permit a confirmed retry: \(retry)")
        }

        func testConfirmedDeleteTimeoutCannotCloseAWorkspaceAfterLateSessionCancellation() async throws {
            let target = WorkspaceModel(
                name: "Gated deletion target",
                repoPaths: [storageRoot.appendingPathComponent("gated-repo").path]
            )
            try writeWorkspace(target)
            try writeLegacyIndex([target])

            let runtime = try await makeRuntime(profileIdentifier: "workspace-delete-session-timeout")
            defer { Task { _ = await runtime.shutdown() } }

            let coordinator = WorkspaceActivityCoordinator(confirmedDeletionTimeout: .milliseconds(100))
            let manager = makeManager(
                windowID: -763,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -763
                ),
                workspaceActivityCoordinator: coordinator
            )
            await manager.awaitInitialized()
            manager.workspaces = [target]
            let targetInManager = try XCTUnwrap(manager.workspace(withID: target.id))
            let activation = await manager.switchWorkspace(to: targetInManager, saveState: false)
            XCTAssertTrue(activation.didSwitch, "Expected the deletion target to be active")

            let gate = WorkspaceDeleteSuspensionGate()
            let sessions = GatedDeletionSessionProvider(gate: gate)
            manager.registerSwitchSessionProvider(sessions)

            let deletionFinished = expectation(description: "confirmed deletion returns while provider is gated")
            let deletionTask = Task {
                defer { deletionFinished.fulfill() }
                return await manager.deleteWorkspacesAsync(
                    workspaceIDs: [target.id],
                    closeOpenWorkspaces: true
                )
            }
            await fulfillment(of: [sessions.cancellationStarted], timeout: 2)
            await fulfillment(of: [deletionFinished], timeout: 2)
            XCTAssertFalse(sessions.wasCancelled, "The gated provider must still be suspended at timeout")

            let unrelated = manager.createEphemeralWorkspace(name: "Unrelated workspace", repoPaths: [])
            let unrelatedSwitch = await manager.switchWorkspace(to: unrelated, saveState: false)
            XCTAssertTrue(unrelatedSwitch.didSwitch, "The timed-out delete must release the window for a new switch")

            let retry = await manager.deleteWorkspacesAsync(
                workspaceIDs: [target.id],
                closeOpenWorkspaces: true
            )
            XCTAssertEqual(retry.deletedWorkspaceIDs, [target.id])

            await gate.open()
            let deletion = await deletionTask.value
            XCTAssertTrue(deletion.deletedWorkspaceIDs.isEmpty)
            XCTAssertTrue(deletion.skippedReasonsByWorkspaceID[target.id]?.contains("timeout") == true)
            await fulfillment(of: [sessions.cancellationFinished], timeout: 2)
            XCTAssertEqual(manager.activeWorkspaceID, unrelated.id)
            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(authoritativeAfter.workspaces.contains {
                $0.document.workspaceID == target.id
            })
        }

        func testFallbackSwitchWaitsForDefaultPublicationBeforeVisibleAgentAdoption() async throws {
            let runtime = try await makeRuntime(profileIdentifier: "fallback-agent-adoption")
            addTeardownBlock { _ = await runtime.shutdown() }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -764)
            let manager = makeManager(windowID: client.windowID, domainWorkspaceAuthorityClient: client)
            let previous = manager.createEphemeralWorkspace(name: "Closing workspace", repoPaths: [])
            let initialSwitch = await manager.switchWorkspace(to: previous, saveState: false)
            XCTAssertEqual(initialSwitch, .switched)
            let started = expectation(description: "creating Default")
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting { _ in
                started.fulfill()
                await gate.wait()
            }
            let admitted = expectation(description: "fallback switch admitted")
            let subscription = manager.$activeWorkspaceSwitch.compactMap(\.self).first().sink { _ in admitted.fulfill() }
            defer { subscription.cancel() }
            let prematurePublication = expectation(description: "active Default before creation")
            prematurePublication.isInverted = true
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { _ in
                prematurePublication.fulfill()
            }
            let close = Task { await manager.closeForConfirmedWorkspaceDeletion(workspaceID: previous.id) }
            await fulfillment(of: [started, admitted], timeout: 2)
            let fallback = manager.getOrCreateSystemWorkspace()
            let snapshot = await client.snapshot()
            XCTAssertTrue(manager.applyDomainWorkspaceProjection(
                [], fileURLsByWorkspaceID: [:], revisionsByWorkspaceID: [:], digestsByWorkspaceID: [:],
                healthByWorkspaceID: [:], catalogRevision: snapshot.catalogRevision,
                preferredActiveWorkspaceID: fallback.id, publicationSequence: snapshot.publicationSequence
            ))
            XCTAssertEqual(manager.getOrCreateSystemWorkspace().id, fallback.id)
            XCTAssertEqual(manager.activeWorkspaceID, previous.id)
            await fulfillment(of: [prematurePublication], timeout: 0.1)
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
            await gate.open()

            let closeFailure = await close.value
            XCTAssertNil(closeFailure)
            let active = try XCTUnwrap(manager.activeWorkspace)
            XCTAssertEqual(active.id, fallback.id)
            let activations = AgentWorkspaceSessionIndexStore()
            activations.receiveWorkspaceSwitchNotification(active)
            let settings = try XCTUnwrap(manager.promptViewModel.apiSettingsViewModel)
            let host = try AgentSessionHostWorkspaceActivation(
                windowID: client.windowID, authority: client, activations: activations,
                resources: .init(files: WorkspaceFileContextStore(), contexts: runtime.contextStore),
                settings: XCTUnwrap(APISettingsRuntimeLease.acquire(from: settings))
            )
            addTeardownBlock { await host.release() }
            let lease = try await host.prepareVisibleWorkspace(fileSystemSettings: GlobalSettingsStore.shared.fileSystemSettingsSnapshot())
            XCTAssertEqual(lease.snapshot.document.workspaceID, fallback.id)
        }

        func testFailedDefaultCreationDropsPlaceholderAndPermitsRetry() async throws {
            let runtime = try await makeRuntime(profileIdentifier: "failed-default-create")
            addTeardownBlock { _ = await runtime.shutdown() }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -766)
            let manager = makeManager(windowID: client.windowID, domainWorkspaceAuthorityClient: client, performInitialWorkspaceActivation: true)
            var failedID: UUID?
            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting { id in
                await MainActor.run {
                    failedID = id
                    guard let workspace = manager.workspace(withID: id) else { return XCTFail("Missing provisional Default") }
                    // A regular file at the directory path prevents this create from writing its document.
                    let directory = manager.workspaceFileURL(for: workspace).deletingLastPathComponent()
                    XCTAssertTrue(FileManager.default.createFile(atPath: directory.path, contents: nil))
                }
            }
            await manager.awaitInitialized()
            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting(nil)
            let rejected = try XCTUnwrap(failedID)
            let canonical = await client.canonicalWorkspaceSnapshot(rejected)
            XCTAssertNil(canonical)
            XCTAssertNil(manager.workspace(withID: rejected))
            XCTAssertNil(manager.activeWorkspaceID)

            let retry = manager.getOrCreateSystemWorkspace()
            XCTAssertNotEqual(retry.id, rejected)
            let result = await manager.switchWorkspace(to: retry, saveState: false)
            XCTAssertEqual(result, .switched)
            XCTAssertEqual(manager.activeWorkspaceID, retry.id)
        }

        func testSaveAndExitRetriesDefaultCreationFromEstablishedProject() async throws {
            let project = WorkspaceModel(name: "Project", repoPaths: [])
            try writeWorkspace(project)
            try writeLegacyIndex([project])
            let runtime = try await makeRuntime(profileIdentifier: "save-and-exit-retry")
            addTeardownBlock { _ = await runtime.shutdown() }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -767)
            let manager = makeManager(windowID: client.windowID, domainWorkspaceAuthorityClient: client)
            let activation = await manager.switchWorkspace(to: project, saveState: false)
            XCTAssertEqual(activation, .switched)

            var failedID: UUID?
            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting { id in
                await MainActor.run {
                    failedID = id
                    guard let workspace = manager.workspace(withID: id) else { return XCTFail("Missing provisional Default") }
                    let directory = manager.workspaceFileURL(for: workspace).deletingLastPathComponent()
                    XCTAssertTrue(FileManager.default.createFile(atPath: directory.path, contents: nil))
                }
            }
            let failed = await manager.saveAndExitToFallback()
            let rejected = try XCTUnwrap(failedID)
            guard case .blocked = failed else { return XCTFail("Expected failed Default creation, got \(failed)") }
            XCTAssertNil(manager.workspace(withID: rejected))
            XCTAssertEqual(manager.activeWorkspaceID, project.id)

            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting(nil)
            let retry = await manager.saveAndExitToFallback()
            XCTAssertEqual(retry, .switched)
            let active = try XCTUnwrap(manager.activeWorkspace)
            XCTAssertTrue(active.isSystemWorkspace)
            XCTAssertNotEqual(active.id, rejected)
            let published = await client.canonicalWorkspaceSnapshot(active.id)
            XCTAssertNotNil(published)
        }

        func testConfirmedDeleteTimeoutReleasesSwitchWhileDefaultWriterIsSuspended() async throws {
            let project = WorkspaceModel(name: "Project", repoPaths: [])
            try writeWorkspace(project)
            try writeLegacyIndex([project])
            let runtime = try await makeRuntime(profileIdentifier: "delete-during-default-create")
            addTeardownBlock { _ = await runtime.shutdown() }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -768)
            let manager = makeManager(
                windowID: client.windowID, domainWorkspaceAuthorityClient: client,
                workspaceActivityCoordinator: WorkspaceActivityCoordinator(confirmedDeletionTimeout: .milliseconds(200))
            )
            let activation = await manager.switchWorkspace(to: project, saveState: false)
            XCTAssertEqual(activation, .switched)
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting { _ in
                await gate.wait()
                XCTAssertFalse(Task.isCancelled)
            }
            let finished = expectation(description: "deletion released its switch before Default creation finished")
            manager.setWorkspaceSwitchDidFinishHandlerForTesting { _ in finished.fulfill() }
            let deletion = await manager.deleteWorkspacesAsync(workspaceIDs: [project.id], closeOpenWorkspaces: true)
            await fulfillment(of: [finished], timeout: 2)
            manager.setWorkspaceSwitchDidFinishHandlerForTesting(nil)
            XCTAssertTrue(deletion.deletedWorkspaceIDs.isEmpty)
            XCTAssertTrue(deletion.skippedReasonsByWorkspaceID[project.id]?.contains("timeout") == true)
            XCTAssertNil(manager.activeWorkspaceSwitch)
            XCTAssertEqual(manager.activeWorkspaceID, project.id)
            let fallback = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))
            let other = manager.createEphemeralWorkspace(name: "Other", repoPaths: [])
            let subsequent = await manager.switchWorkspace(to: other, saveState: false)
            XCTAssertEqual(subsequent, .switched)
            await gate.open()
            try await assertDefaultWasPublished(fallback, client: client)
            XCTAssertEqual(manager.activeWorkspaceID, other.id)
        }

        func testClosingWindowReleasesPendingDefaultSwitchBeforeWriterCompletes() async throws {
            let runtime = try await makeRuntime(profileIdentifier: "close-during-default-create")
            addTeardownBlock { _ = await runtime.shutdown() }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -769)
            let manager = makeManager(windowID: client.windowID, domainWorkspaceAuthorityClient: client)
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setSystemWorkspaceCreationWillPublishHandlerForTesting { _ in
                await gate.wait()
                XCTAssertFalse(Task.isCancelled)
            }
            let fallback = manager.getOrCreateSystemWorkspace()
            let admitted = expectation(description: "Default switch admitted")
            let subscription = manager.$activeWorkspaceSwitch.compactMap(\.self).first().sink { _ in admitted.fulfill() }
            defer { subscription.cancel() }
            let finished = expectation(description: "closing window released its switch")
            let activation = Task {
                defer { finished.fulfill() }
                return await manager.switchWorkspace(to: fallback, saveState: false)
            }
            await fulfillment(of: [admitted], timeout: 2)
            manager.prepareForWindowClose()
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertNil(manager.activeWorkspaceSwitch)
            await gate.open()
            let result = await activation.value
            guard case .cancelled = result else { return XCTFail("Expected closing switch to cancel, got \(result)") }
            try await assertDefaultWasPublished(fallback, client: client)
            XCTAssertNil(manager.activeWorkspaceID)
        }

        private func assertDefaultWasPublished(_ workspace: WorkspaceModel, client: DomainWorkspaceAuthorityClient) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while await client.canonicalWorkspaceSnapshot(workspace.id) == nil {
                guard ContinuousClock.now < deadline else { return XCTFail("Shared writer did not publish Default") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func testInitialPersistedDefaultCanActivateBeforeCatalogBootstrap() async throws {
            var system = WorkspaceModel(name: "Default", repoPaths: [])
            system.isSystemWorkspace = true
            try writeWorkspace(system)
            try writeLegacyIndex([system])
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: "cold-default-\(UUID())",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state"),
                workspaceStorageDirectory: storageRoot, eventDirectory: storageRoot.appendingPathComponent("events"),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp"), externalReloadInterval: nil
            ))
            addTeardownBlock { _ = await runtime.shutdown() }
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -765)
            let manager = makeManager(windowID: client.windowID, domainWorkspaceAuthorityClient: client, performInitialWorkspaceActivation: true)
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
                let bootstrappedRecord = await client.canonicalWorkspaceSnapshot(id)
                XCTAssertNil(bootstrappedRecord, "Reading the persisted welcome workspace must not bootstrap the catalog")
            }
            await manager.awaitInitialized()
            XCTAssertEqual(manager.activeWorkspaceID, system.id)
        }

        func testConfirmedDeleteTimeoutCannotPublishALateFallbackWorkspace() async throws {
            let target = WorkspaceModel(
                name: "Late fallback target",
                repoPaths: [storageRoot.appendingPathComponent("late-fallback-repo").path]
            )
            try writeWorkspace(target)
            try writeLegacyIndex([target])

            let runtime = try await makeRuntime(profileIdentifier: "workspace-delete-late-fallback")
            defer { Task { _ = await runtime.shutdown() } }

            let coordinator = WorkspaceActivityCoordinator(confirmedDeletionTimeout: .milliseconds(100))
            let manager = makeManager(
                windowID: -760,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -760
                ),
                workspaceActivityCoordinator: coordinator
            )
            await manager.awaitInitialized()
            manager.workspaces = [target]
            let targetInManager = try XCTUnwrap(manager.workspace(withID: target.id))
            let activation = await manager.switchWorkspace(to: targetInManager, saveState: false)
            XCTAssertTrue(activation.didSwitch, "Expected the deletion target to be active")
            let fallback = manager.getOrCreateSystemWorkspace()

            var publishedWorkspaceIDs: [UUID] = []
            let listenerToken = manager.addWorkspaceDidSwitchListener(label: "late-fallback-test") { workspace in
                if let workspace {
                    publishedWorkspaceIDs.append(workspace.id)
                }
            }
            defer { manager.removeWorkspaceDidSwitchListener(listenerToken) }

            let fallbackLoadStarted = expectation(description: "fallback reached publication gate")
            let fallbackSwitchFinished = expectation(description: "late fallback operation finished")
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { workspaceID in
                guard workspaceID == fallback.id else { return }
                fallbackLoadStarted.fulfill()
                await gate.wait()
            }
            manager.setWorkspaceSwitchDidFinishHandlerForTesting { _ in
                fallbackSwitchFinished.fulfill()
            }

            let deletionFinished = expectation(description: "confirmed deletion returns after fallback timeout")
            let deletionTask = Task {
                defer { deletionFinished.fulfill() }
                return await manager.deleteWorkspacesAsync(
                    workspaceIDs: [target.id],
                    closeOpenWorkspaces: true
                )
            }
            await fulfillment(of: [fallbackLoadStarted, deletionFinished], timeout: 2)
            let deletion = await deletionTask.value
            XCTAssertTrue(deletion.deletedWorkspaceIDs.isEmpty, "\(deletion)")
            XCTAssertTrue(
                deletion.skippedReasonsByWorkspaceID[target.id]?.contains("timeout") == true,
                "Expected the fallback switch to time out, got \(deletion)"
            )
            XCTAssertEqual(manager.activeWorkspaceID, target.id)

            await gate.open()
            await fulfillment(of: [fallbackSwitchFinished], timeout: 2)
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
            manager.setWorkspaceSwitchDidFinishHandlerForTesting(nil)

            XCTAssertEqual(manager.activeWorkspaceID, target.id)
            XCTAssertFalse(
                publishedWorkspaceIDs.contains(fallback.id),
                "A timed-out deletion must not publish a late fallback activation"
            )
            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(authoritativeAfter.workspaces.contains {
                $0.document.workspaceID == target.id
            })
        }

        func testConfirmedDeleteReturnsRetryableBusyForAnAlreadyRunningSwitch() async throws {
            let previous = WorkspaceModel(
                name: "Previous workspace",
                repoPaths: [storageRoot.appendingPathComponent("previous-repo").path]
            )
            let target = WorkspaceModel(
                name: "Cancelled switch target",
                repoPaths: [storageRoot.appendingPathComponent("cancelled-switch-repo").path]
            )
            try writeWorkspace(previous)
            try writeWorkspace(target)
            try writeLegacyIndex([previous, target])

            let runtime = try await makeRuntime(profileIdentifier: "workspace-delete-cancelled-switch")
            defer { Task { _ = await runtime.shutdown() } }

            let coordinator = WorkspaceActivityCoordinator(confirmedDeletionTimeout: .milliseconds(100))
            let manager = makeManager(
                windowID: -759,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -759
                ),
                workspaceActivityCoordinator: coordinator
            )
            await manager.awaitInitialized()
            manager.workspaces = [previous, target]
            let previousInManager = try XCTUnwrap(manager.workspace(withID: previous.id))
            let targetInManager = try XCTUnwrap(manager.workspace(withID: target.id))
            let previousActivation = await manager.switchWorkspace(to: previousInManager, saveState: false)
            XCTAssertTrue(previousActivation.didSwitch, "Expected the previous workspace to be active")

            let targetPublicationStarted = expectation(description: "target switch reached publication gate")
            let targetPublicationGate = WorkspaceDeleteSuspensionGate()
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { workspaceID in
                guard workspaceID == target.id else { return }
                targetPublicationStarted.fulfill()
                await targetPublicationGate.wait()
            }

            let switchTask = Task {
                await manager.switchWorkspace(to: targetInManager, saveState: false)
            }
            await fulfillment(of: [targetPublicationStarted], timeout: 2)

            let deletionFinished = expectation(description: "deletion returns while switch is active")
            let deletionTask = Task {
                defer { deletionFinished.fulfill() }
                return await manager.deleteWorkspacesAsync(
                    workspaceIDs: [target.id],
                    closeOpenWorkspaces: true
                )
            }
            await fulfillment(of: [deletionFinished], timeout: 2)
            let deletion = await deletionTask.value
            XCTAssertTrue(deletion.deletedWorkspaceIDs.isEmpty, "\(deletion)")
            XCTAssertTrue(
                deletion.skippedReasonsByWorkspaceID[target.id]?.contains("in progress") == true,
                "Expected a retryable busy result, got \(deletion)"
            )
            XCTAssertEqual(manager.activeWorkspaceID, previous.id)
            XCTAssertEqual(manager.activeWorkspaceSwitch?.targetWorkspaceID, target.id)

            await targetPublicationGate.open()
            let switchResult = await switchTask.value
            manager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)

            XCTAssertTrue(switchResult.didSwitch, "Deletion must not cancel the user's switch")
            XCTAssertEqual(manager.activeWorkspaceID, target.id)
            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(authoritativeAfter.workspaces.contains {
                $0.document.workspaceID == target.id
            })
        }

        func testDirectSaveRejectsDeletionObservedAfterAuthoritySnapshot() async throws {
            let target = WorkspaceModel(
                name: "Stale rename target",
                repoPaths: [storageRoot.appendingPathComponent("stale-rename-repo").path]
            )
            try writeWorkspace(target)
            try writeLegacyIndex([target])

            let runtime = try await makeRuntime(profileIdentifier: "workspace-stale-direct-save")
            defer { Task { _ = await runtime.shutdown() } }

            let manager = makeManager(
                windowID: -761,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -761
                )
            )
            await manager.awaitInitialized()
            manager.workspaces = [target]
            let targetInManager = try XCTUnwrap(manager.workspace(withID: target.id))
            var staleRename = targetInManager
            staleRename.name = "Stale rename after deletion"

            let snapshotCaptured = expectation(description: "direct save observed the authority snapshot")
            let gate = WorkspaceDeleteSuspensionGate()
            manager.setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting { workspaceID in
                guard workspaceID == target.id else { return }
                snapshotCaptured.fulfill()
                await gate.wait()
            }
            let saveTask = Task {
                () -> (
                    succeeded: Bool,
                    authorityOutcome: DomainCommandOutcome?,
                    workingCommitted: Bool,
                    localProjectionPresentAtFailure: Bool,
                    errorDescription: String?
                ) in
                do {
                    _ = try await manager.saveWorkspaceToFileAsync(
                        staleRename,
                        source: .renameWorkspace
                    )
                    return (true, nil, false, false, nil)
                } catch let error as DomainWorkspaceAuthorityOperationError {
                    return (
                        false,
                        error.outcome,
                        error.workingCommitted,
                        manager.workspace(withID: target.id) != nil,
                        nil
                    )
                } catch {
                    return (
                        false,
                        nil,
                        false,
                        manager.workspace(withID: target.id) != nil,
                        error.localizedDescription
                    )
                }
            }
            await fulfillment(of: [snapshotCaptured], timeout: 2)
            XCTAssertNotNil(
                manager.workspace(withID: target.id),
                "The save must retain its local projection while the authority snapshot is suspended."
            )

            let deletion = await manager.deleteWorkspacesAsync(workspaceIDs: [target.id])
            XCTAssertEqual(deletion.deletedWorkspaceIDs, [target.id])

            await gate.open()
            let saveResult = await saveTask.value
            manager.setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting(nil)
            XCTAssertFalse(
                saveResult.succeeded,
                "The stale direct save unexpectedly succeeded after confirmed deletion."
            )
            if let saveOutcome = saveResult.authorityOutcome {
                XCTAssertEqual(saveOutcome.disposition, .invalid)
                XCTAssertEqual(saveOutcome.errorCode, .workspaceUnavailable)
                XCTAssertFalse(saveResult.workingCommitted)
                XCTAssertEqual(
                    WorkspacePersistenceFailureCategory.classify(domainErrorCode: saveOutcome.errorCode),
                    .workspaceChanged
                )
            } else {
                // WorkspaceDirectWriteError is file-private; its exact localized error is the
                // only observable signal for the local-projection guard.
                XCTAssertFalse(
                    saveResult.localProjectionPresentAtFailure,
                    "A local unavailable error must follow removal of the manager projection."
                )
                XCTAssertEqual(
                    saveResult.errorDescription,
                    "The workspace is no longer available for persistence."
                )
            }

            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(authoritativeAfter.workspaces.contains {
                $0.document.workspaceID == target.id
            })
            XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workspaceFileURL(for: staleRename).path))
        }

        func testAwaitedAndScheduledSavesShareOwnerOrderingAndCancellationOnlyWithdrawsTheWaiter() async throws {
            for (label, publicFirst, cancelWaitingPublic) in [
                ("scheduled then awaited", false, false),
                ("awaited then scheduled", true, false),
                ("cancel awaited behind scheduled", false, true)
            ] {
                let commandEntered = expectation(description: "\(label): predecessor reached real authority command")
                let successorRegistered = expectation(description: "\(label): successor registered behind predecessor")
                let cancelledWaiterFinished = cancelWaitingPublic
                    ? expectation(description: "\(label): cancelled waiter completed while predecessor remains held")
                    : nil
                let commandGate = WorkspaceDeleteSuspensionGate()
                let commands = WorkspaceOrderedSaveCommands()
                try await withProjectionSaveFixture(configureClient: { client in
                    client.commandWillExecuteForTesting = { envelope in
                        guard case let .replaceWorkingDocument(document) = envelope.command else { return }
                        let submitted = try? JSONDecoder().decode(WorkspaceModel.self, from: document.documentBytes)
                        let pinned = submitted?.composeTabs.first?.isPinned
                        XCTAssertNotNil(pinned)
                        let position = await commands.record(pinned ?? false)
                        if position == 1 {
                            commandEntered.fulfill()
                            await commandGate.wait()
                            XCTAssertFalse(Task.isCancelled, "Cancelling an acknowledgement must not cancel its predecessor")
                        }
                    }
                }) { fixture in
                    let manager = fixture.manager
                    await fixture.bridge.stopAndJoinForTesting()
                    manager.activeWorkspace = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    manager.workspaces[index].composeTabs[0].isPinned = true
                    manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                    var firstPublic: Task<WorkspacePersistenceOutcome, Never>?
                    var secondPublic: Task<WorkspacePersistenceOutcome, Never>?
                    if publicFirst {
                        firstPublic = Task { await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: fixture.workspace.id) }
                    } else {
                        // This public entry schedules an owning save without also arming
                        // poll capture's separate coalesced working-document publisher.
                        manager.updatePromptText("Scheduled predecessor")
                    }
                    do {
                        try await self.awaitSaveCheckpoint(commandEntered)
                        let beforeValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                        let before = try XCTUnwrap(beforeValue)
                        let beforeModel = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
                        XCTAssertFalse(beforeModel.composeTabs[0].isPinned, "The command gate precedes the real first write")

                        manager.workspaces[index].composeTabs[0].isPinned = false
                        manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                        var predecessorsAtAdmission: Int?
                        manager.ownSaveDidRegisterHandlerForTesting = { workspaceID, predecessorCount in
                            guard workspaceID == fixture.workspace.id else { return }
                            predecessorsAtAdmission = predecessorCount
                            successorRegistered.fulfill()
                        }
                        if publicFirst {
                            manager.updatePromptText("Scheduled successor")
                        } else {
                            secondPublic = Task {
                                defer { cancelledWaiterFinished?.fulfill() }
                                return await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: fixture.workspace.id)
                            }
                        }
                        try await self.awaitSaveCheckpoint(successorRegistered)
                        manager.ownSaveDidRegisterHandlerForTesting = nil
                        XCTAssertEqual(predecessorsAtAdmission, 1, "The actual successor admission must join the held owning save")
                        let heldCommands = await commands.pinnedValues
                        XCTAssertEqual(heldCommands, [true], "No successor authority command may bypass its predecessor")
                        let stillHeldValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                        let stillHeld = try XCTUnwrap(stillHeldValue)
                        XCTAssertEqual(stillHeld.revisions, before.revisions)
                        XCTAssertEqual(stillHeld.document.contentDigest, before.document.contentDigest)

                        if cancelWaitingPublic {
                            let waiter = try XCTUnwrap(secondPublic)
                            waiter.cancel()
                            try await self.awaitSaveCheckpoint(XCTUnwrap(cancelledWaiterFinished))
                            let cancelled = await waiter.value
                            XCTAssertFalse(cancelled.acceptedForLifecycleAdmission)
                            let commandsAfterCancellation = await commands.pinnedValues
                            XCTAssertEqual(commandsAfterCancellation, [true])
                        }
                        await commandGate.open()
                        if let firstPublic {
                            let first = await firstPublic.value
                            XCTAssertTrue(first.acceptedForLifecycleAdmission, "\(label): \(first)")
                        }
                        if let secondPublic, !cancelWaitingPublic {
                            let second = await secondPublic.value
                            XCTAssertTrue(second.acceptedForLifecycleAdmission, "\(label): \(second)")
                        }
                        // This joins the scheduled half of the test, not a compensating save.
                        await manager.debugDrainScheduledSaves()
                        let finalValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                        let final = try XCTUnwrap(finalValue)
                        let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: final.document.documentBytes)
                        let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: final.document.fileURL))
                        XCTAssertNil(final.revisions.dirtyRevision)
                        XCTAssertEqual(canonical.composeTabs[0].isPinned, cancelWaitingPublic)
                        XCTAssertEqual(disk.composeTabs[0].isPinned, cancelWaitingPublic)
                        XCTAssertFalse(
                            try XCTUnwrap(manager.workspace(withID: fixture.workspace.id)).composeTabs[0].isPinned,
                            "Cancellation keeps the unsaved local successor; it cannot roll back the user's edit"
                        )
                        let completedCommands = await commands.pinnedValues
                        XCTAssertEqual(completedCommands, cancelWaitingPublic ? [true] : [true, false])
                        try await self.assertCanonicalAndDiskRemain(final, in: fixture)
                    } catch {
                        manager.ownSaveDidRegisterHandlerForTesting = nil
                        await commandGate.open()
                        if let firstPublic { _ = await firstPublic.value }
                        if let secondPublic { _ = await secondPublic.value }
                        await manager.debugDrainScheduledSaves()
                        throw error
                    }
                }
            }
        }

        func testUnchangedPollCapturePreservesExpansionOrderTimestampsAndCanonicalRevision() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let folders = ["First", "Second"].map { name in
                    let path = self.storageRoot.appendingPathComponent(name, isDirectory: true).path
                    return FolderViewModel(
                        folder: Folder(name: name, path: path, modificationDate: .distantPast),
                        rootPath: path,
                        isExpanded: true
                    )
                }
                folders.forEach { manager.fileManager.addRootFolder($0) }
                _ = try await self.establishActiveCaptureBaseline(fixture)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                let liveOrder = manager.fileManager.snapshotExpandedFolderFullPaths()
                XCTAssertEqual(liveOrder.count, 2)
                manager.workspaces[index].composeTabs[0].expandedFolders = Array(liveOrder.reversed())
                // A queued equal UI observation must not turn Set ordering into a content edit.
                manager.publishActiveComposeTabSnapshot()
                manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                let reorderSave = await manager.pollAndSaveStateWithOutcomeAsync()
                XCTAssertTrue(reorderSave.acceptedForLifecycleAdmission, "\(reorderSave)")
                let baseline = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                XCTAssertNotEqual(baseline.composeTabs[0].expandedFolders, liveOrder)
                let beforeValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(baseline.id)
                let before = try XCTUnwrap(beforeValue)
                XCTAssertNil(before.revisions.dirtyRevision)
                manager.resetWorkspaceSaveDiagnosticsForTesting()
                var captureEmissions = 0
                let observation = manager.composeTabSnapshotPublisher().sink { _ in captureEmissions += 1 }
                defer { observation.cancel() }

                // An equal observer emission can dirty the version without changing content.
                // Exercise the admitted timer path, not only its already-clean early return.
                manager.markWorkspaceDirty(workspaceID: baseline.id)
                await manager.debugPerformPollTimerSave()
                await manager.debugPerformPollTimerSave()

                XCTAssertEqual(manager.workspace(withID: baseline.id), baseline)
                XCTAssertEqual(captureEmissions, 0, "A no-op capture must not invalidate tab consumers")
                XCTAssertEqual(manager.workspaceSaveDiagnosticsForTesting(workspaceID: baseline.id).capturePublicationCount, 0)
                XCTAssertEqual(manager.debugLastSavedVersionForWorkspace(baseline.id), manager.debugStateVersionForWorkspace(baseline.id))
                XCTAssertFalse(manager.debugHasUnsavedWorkingPublication(baseline.id))
                try await self.assertCanonicalAndDiskRemain(before, in: fixture)

                // Membership changes remain real content, even though ordering-only changes do not.
                folders[0].isExpanded = false
                let changed = await manager.pollAndSaveStateWithOutcomeAsync()
                XCTAssertTrue(changed.acceptedForLifecycleAdmission, "\(changed)")
                let afterValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(baseline.id)
                let after = try XCTUnwrap(afterValue)
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
                XCTAssertEqual(Set(canonical.composeTabs[0].expandedFolders), Set([folders[1].standardizedFullPath]))
                XCTAssertGreaterThan(canonical.composeTabs[0].lastModified, baseline.composeTabs[0].lastModified)
                XCTAssertGreaterThan(canonical.dateModified, baseline.dateModified)
                XCTAssertGreaterThan(after.revisions.workingRevision, before.revisions.workingRevision)
                XCTAssertNil(after.revisions.dirtyRevision)
                XCTAssertEqual(manager.workspaceSaveDiagnosticsForTesting(workspaceID: baseline.id).capturePublicationCount, 1)
                try await self.assertCanonicalAndDiskRemain(after, in: fixture)
            }
        }

        func testUnchangedCaptureStillPersistsAnEarlierStoredMetadataEdit() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let baseline = try await self.establishActiveCaptureBaseline(fixture)
                let beforeValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(baseline.id)
                let before = try XCTUnwrap(beforeValue)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == baseline.id })
                manager.workspaces[index].composeTabs[0].isPinned = true
                manager.markWorkspaceDirty(workspaceID: baseline.id)
                manager.resetWorkspaceSaveDiagnosticsForTesting()

                let result = await manager.pollAndSaveStateWithOutcomeAsync()

                XCTAssertTrue(result.acceptedForLifecycleAdmission, "\(result)")
                let afterValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(baseline.id)
                let after = try XCTUnwrap(afterValue)
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
                XCTAssertTrue(canonical.composeTabs[0].isPinned)
                XCTAssertEqual(canonical.composeTabs[0].lastModified, baseline.composeTabs[0].lastModified)
                XCTAssertEqual(canonical.dateModified, baseline.dateModified)
                XCTAssertGreaterThan(after.revisions.workingRevision, before.revisions.workingRevision)
                XCTAssertNil(after.revisions.dirtyRevision)
                XCTAssertEqual(manager.workspaceSaveDiagnosticsForTesting(workspaceID: baseline.id).capturePublicationCount, 0)
                try await self.assertCanonicalAndDiskRemain(after, in: fixture)
            }
        }

        func testSaveCaptureIncludesBeforeSaveEditsBeforeDecidingItIsUnchanged() async throws {
            let flushedText = "Pending editor text flushed by its owner"
            let observed = expectation(description: "real deferred prompt observation completed")
            let observationGate = WorkspaceDeleteSuspensionGate()
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let baseline = try await self.establishActiveCaptureBaseline(fixture)
                let workspaceID = baseline.id
                // Hold after the save captures its version, not before the capture. The real
                // observation must finish before prepared bytes can authorize the write.
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, _ in
                    guard id == workspaceID else { return }
                    await observationGate.wait()
                }
                var conflicts: [[String: String]] = []
                manager.setWorkspaceSaveConflictHandlerForTesting { conflicts.append($0) }
                manager.deferredPromptObservationDidFinishForTesting = { text in
                    guard text == flushedText else { return }
                    observed.fulfill()
                    Task { await observationGate.open() }
                }
                var callbackCount = 0
                let listener = manager.addBeforeSaveListener { workspace in
                    XCTAssertEqual(workspace.id, baseline.id)
                    callbackCount += 1
                    manager.promptViewModel.promptText = flushedText
                }
                defer {
                    manager.removeBeforeSaveListener(listener)
                    manager.deferredPromptObservationDidFinishForTesting = nil
                    manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                    manager.setWorkspaceSaveConflictHandlerForTesting(nil)
                    Task { await observationGate.open() }
                }
                manager.markWorkspaceDirty(workspaceID: baseline.id)
                manager.resetWorkspaceSaveDiagnosticsForTesting()

                let saving = Task { await manager.pollAndSaveStateWithOutcomeAsync() }
                do {
                    try await self.awaitSaveCheckpoint(observed)
                } catch {
                    await observationGate.open()
                    _ = await saving.value
                    throw error
                }
                let result = await saving.value

                XCTAssertTrue(result.acceptedForLifecycleAdmission, "\(result)")
                XCTAssertEqual(callbackCount, 1, "Value-only save conflicts: \(conflicts)")
                let afterValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(baseline.id)
                let after = try XCTUnwrap(afterValue)
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
                XCTAssertEqual(canonical.composeTabs[0].promptText, "Pending editor text flushed by its owner")
                XCTAssertEqual(canonical.currentPromptText, canonical.composeTabs[0].promptText)
                XCTAssertGreaterThan(canonical.composeTabs[0].lastModified, baseline.composeTabs[0].lastModified)
                XCTAssertGreaterThan(canonical.dateModified, baseline.dateModified)
                XCTAssertNil(after.revisions.dirtyRevision)
                XCTAssertEqual(manager.workspaceSaveDiagnosticsForTesting(workspaceID: baseline.id).capturePublicationCount, 1)
                try await self.assertCanonicalAndDiskRemain(after, in: fixture)
            }
        }

        func testUnchangedRefreshProtectsSelectionAndReleasesOnlyItsOwnSnapshotSuspension() async throws {
            for preexistingSuspension in [false, true] {
                try await WorkspaceAuthorityRootTestFixture.withFixture(rootNames: ["A"]) { fixture in
                    let manager = try XCTUnwrap(fixture.manager)
                    let workspace = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                    manager.promptViewModel.loadComposeTabsFromWorkspace(workspace)
                    let selectedPath = fixture.rootPaths[0] + "/README.md"
                    try await fixture.selectFixtureFiles([selectedPath])
                    let baseline = try XCTUnwrap(manager.workspace(withID: workspace.id))
                    let tabID = try XCTUnwrap(baseline.activeComposeTabID)
                    let savedSelection = try XCTUnwrap(manager.composeTabSnapshot(for: tabID)).selection
                    XCTAssertEqual(savedSelection.selectedPaths, [selectedPath])
                    XCTAssertEqual(fixture.files.snapshotSelection(), savedSelection)
                    manager.resetWorkspaceSaveDiagnosticsForTesting()
                    if preexistingSuspension {
                        manager.setSnapshotsSuspended(true, forTabID: tabID)
                    }
                    defer {
                        manager.rootReconciliationGateForTesting = nil
                        manager.setSnapshotsSuspended(false, forTabID: tabID)
                    }

                    let entered = XCTestExpectation(description: "refresh held after unchanged capture")
                    let gate = fixture.makeGate()
                    var held = false
                    manager.rootReconciliationGateForTesting = { event in
                        guard event.ticket.workspaceID == workspace.id,
                              event.phase == .beforeCompletion, !held else { return }
                        held = true
                        entered.fulfill()
                        await gate.wait()
                    }
                    let refresh = fixture.startOwnedTask {
                        await manager.refreshWorkspace(soft: true, for: baseline)
                    }
                    try await fixture.awaitGateEvent(entered)
                    XCTAssertTrue(manager.isRefreshing)
                    XCTAssertEqual(manager.workspaceSaveDiagnosticsForTesting(workspaceID: workspace.id).capturePublicationCount, 0)

                    // Exercise the real snapshot publisher with refresh's temporary empty UI state.
                    let selectedFile = try XCTUnwrap(fixture.files.selectedFiles.first { $0.fullPath == selectedPath })
                    fixture.files.setFileToggled(selectedFile, isToggled: false)
                    XCTAssertTrue(fixture.files.snapshotSelection().selectedPaths.isEmpty)
                    manager.publishActiveComposeTabSnapshot()
                    XCTAssertEqual(manager.composeTabSnapshot(for: tabID)?.selection, savedSelection)

                    if preexistingSuspension {
                        // Exit before nested restore owners run: this refresh must not release a
                        // suspension that the original owner installed before refresh began.
                        refresh.cancel()
                    }
                    gate.release()
                    try await fixture.perform("refresh releases its snapshot ownership") { await refresh.value }
                    XCTAssertFalse(manager.isRefreshing)
                    try await fixture.settle()
                    let after = try await fixture.capturePassive()
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.canonical.document.documentBytes)
                    XCTAssertEqual(after.model.composeTabs.first { $0.id == tabID }?.selection, savedSelection)
                    XCTAssertEqual(canonical.composeTabs.first { $0.id == tabID }?.selection, savedSelection)
                    XCTAssertEqual(after.disk.composeTabs.first { $0.id == tabID }?.selection, savedSelection)

                    if !preexistingSuspension {
                        XCTAssertEqual(after.selection, savedSelection, "Completed refresh restores the selected file")
                        let restoredFile = try XCTUnwrap(fixture.files.selectedFiles.first { $0.fullPath == selectedPath })
                        fixture.files.setFileToggled(restoredFile, isToggled: false)
                    }
                    XCTAssertTrue(fixture.files.snapshotSelection().selectedPaths.isEmpty)
                    manager.publishActiveComposeTabSnapshot()
                    if preexistingSuspension {
                        XCTAssertEqual(manager.composeTabSnapshot(for: tabID)?.selection, savedSelection)
                        manager.setSnapshotsSuspended(false, forTabID: tabID)
                        manager.publishActiveComposeTabSnapshot()
                    }
                    XCTAssertEqual(manager.composeTabSnapshot(for: tabID)?.selection.selectedPaths, [])
                }
            }
        }

        private func establishActiveCaptureBaseline(_ fixture: ProjectionSaveFixture) async throws -> WorkspaceModel {
            await fixture.bridge.stopAndJoinForTesting()
            let manager = fixture.manager
            let workspace = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
            manager.activeWorkspace = workspace
            manager.promptViewModel.loadComposeTabsFromWorkspace(workspace)
            manager.markWorkspaceDirty(workspaceID: workspace.id)
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync()
            XCTAssertTrue(outcome.acceptedForLifecycleAdmission, "\(outcome)")
            XCTAssertFalse(manager.debugHasUnsavedWorkingPublication(workspace.id))
            return try XCTUnwrap(manager.workspace(withID: workspace.id))
        }

        func testCurrentModelSaveRecapturesRestoredProjectionWithoutDirtyVersionChange() async throws {
            try await assertSaveAfterRestoredProjection(explicitProposal: false)
        }

        func testOwnWholeModelReceiptsAuthorizeLaterEditsWithoutProjection() async throws {
            try await withProjectionSaveFixture { fixture in
                await fixture.bridge.stopAndJoinForTesting()
                let generation = fixture.bridge.projectionObservationStateForTesting.generation
                let manager = fixture.manager
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                let initial = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                var previousRevision = try XCTUnwrap(initial).revisions.workingRevision
                for (step, prompt) in ["Working one", "Saved two", "Working three", "Saved four"].enumerated() {
                    manager.workspaces[index].composeTabs[0].promptText = prompt
                    manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                    let local = manager.workspaces[index]
                    if step.isMultiple(of: 2) {
                        await manager.debugPublishWorkingDocumentToDomainAuthority(local)
                    } else {
                        _ = try await manager.saveWorkspaceToFileAsync(local)
                    }
                    let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let current = try XCTUnwrap(snapshot)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: current.document.documentBytes)
                    XCTAssertGreaterThan(current.revisions.workingRevision, previousRevision)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, prompt)
                    XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: fixture.workspace.id).digest, current.document.contentDigest)
                    if !step.isMultiple(of: 2) {
                        XCTAssertNil(current.revisions.dirtyRevision)
                        try await self.assertCanonicalAndDiskRemain(current, in: fixture)
                    }
                    previousRevision = current.revisions.workingRevision
                }
                XCTAssertEqual(
                    fixture.bridge.projectionObservationStateForTesting.generation,
                    generation,
                    "Own write receipts must advance lineage without a presentation projection"
                )
            }
        }

        func testCanonicalComposeInputJoinsItsPublisherWithoutAdoptingNewEditsOrCancellingCommit() async throws {
            enum Change: CaseIterable { case none, localEdit, cancellation }
            for change in Change.allCases {
                let committed = expectation(description: "input publication committed \(change)")
                let responseGate = WorkspaceDeleteSuspensionGate()
                let counter = WorkspaceSavePreparationCounter()
                try await withProjectionSaveFixture(configureClient: { client in
                    let store = client.store
                    client.commandWillExecuteForTesting = { envelope in
                        guard case .replaceWorkingDocument = envelope.command,
                              await counter.increment() == 1 else { return }
                        let outcome = await store.execute(envelope)
                        XCTAssertEqual(outcome.disposition, .applied)
                        committed.fulfill()
                        await responseGate.wait()
                        XCTAssertFalse(Task.isCancelled, "Cancelling an input waiter must not cancel the originating publication")
                    }
                }) { fixture in
                    let manager = fixture.manager
                    await fixture.bridge.stopAndJoinForTesting()
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    let tabID = manager.workspaces[index].composeTabs[0].id
                    manager.workspaces[index].composeTabs[0].promptText = "Canonical input before launch"
                    manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                    let publication = Task {
                        try await manager.publishCanonicalComposeInput(workspaceID: fixture.workspace.id, tabID: tabID)
                    }
                    do {
                        try await self.awaitSaveCheckpoint(committed)
                        switch change {
                        case .none: break
                        case .localEdit:
                            manager.workspaces[index].composeTabs[0].promptText = "New local input belongs to a later request"
                            manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                        case .cancellation: publication.cancel()
                        }
                        await responseGate.open()
                        let result = await publication.result
                        if case .none = change {
                            let snapshot = try result.get()
                            let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                            XCTAssertEqual(decoded.composeTabs[0].promptText, "Canonical input before launch")
                            XCTAssertNotNil(snapshot.revisions.dirtyRevision, "Working publication is not a saved-document or session durability ACK")
                        } else {
                            switch result {
                            case .success: XCTFail("A stale or cancelled input request cannot capture successor input")
                            case let .failure(error):
                                if case .cancellation = change { XCTAssertTrue(error is CancellationError) }
                            }
                        }
                        if case .localEdit = change {
                            XCTAssertEqual(manager.workspaces[index].composeTabs[0].promptText, "New local input belongs to a later request")
                        }
                        let actualValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                        let actual = try XCTUnwrap(actualValue)
                        XCTAssertNotNil(actual.revisions.dirtyRevision, "A refused capture must not erase or replay an already committed working write")
                    } catch {
                        await responseGate.open()
                        _ = await publication.result
                        throw error
                    }
                }
            }
        }

        func testSaveJoinsCancelledOwnPublisherAndPersistsItsNewerLocalDescendant() async throws {
            let authorityCommitted = expectation(description: "predecessor committed before its response")
            let publisherCancelled = expectation(description: "ordinary save cancels and joins its predecessor")
            let responseGate = WorkspaceDeleteSuspensionGate()
            let counter = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                let store = client.store
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command else { return }
                    guard await counter.increment() == 1 else { return }
                    let outcome = await store.execute(envelope)
                    XCTAssertEqual(outcome.disposition, .applied)
                    await withTaskCancellationHandler {
                        authorityCommitted.fulfill()
                        await responseGate.wait()
                        XCTAssertTrue(Task.isCancelled, "The save must cancel its still-held predecessor")
                        let replay = await store.execute(envelope)
                        XCTAssertEqual(replay.disposition, .deduplicated)
                    } onCancel: {
                        publisherCancelled.fulfill()
                    }
                }
            }) { fixture in
                let manager = fixture.manager
                await fixture.bridge.stopAndJoinForTesting()
                let generation = fixture.bridge.projectionObservationStateForTesting.generation
                let baseline = manager.debugDomainAuthorityBaseline(for: fixture.workspace.id)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[index].composeTabs[0].promptText = "Committed predecessor B"
                manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                let submitted = manager.workspaces[index]
                let publication = Task { await manager.debugPublishWorkingDocumentToDomainAuthority(submitted) }
                var successorSave: Task<URL, Error>?
                do {
                    try await self.awaitSaveCheckpoint(authorityCommitted)
                    let committedValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let committed = try XCTUnwrap(committedValue)
                    let canonicalB = try JSONDecoder().decode(WorkspaceModel.self, from: committed.document.documentBytes)
                    XCTAssertEqual(canonicalB.composeTabs[0].promptText, submitted.composeTabs[0].promptText)
                    XCTAssertNotNil(committed.revisions.dirtyRevision)
                    XCTAssertGreaterThan(committed.revisions.workingRevision, try XCTUnwrap(baseline.revisions).workingRevision)
                    XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: fixture.workspace.id).revisions, baseline.revisions)
                    XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: fixture.workspace.id).digest, baseline.digest)

                    manager.workspaces[index].composeTabs[0].promptText = "Newer local descendant C"
                    manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                    let newer = manager.workspaces[index]
                    manager.resetWorkspaceSaveDiagnosticsForTesting()
                    let save = Task { try await manager.saveWorkspaceToFileAsync(newer) }
                    successorSave = save
                    try await self.awaitSaveCheckpoint(publisherCancelled)
                    XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: fixture.workspace.id).digest, baseline.digest)
                    await responseGate.open()
                    let url = try await save.value
                    await publication.value

                    let savedValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let saved = try XCTUnwrap(savedValue)
                    let canonicalC = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                    XCTAssertEqual(url, saved.document.fileURL)
                    XCTAssertEqual(canonicalC.composeTabs[0].promptText, newer.composeTabs[0].promptText)
                    XCTAssertEqual(manager.workspace(withID: fixture.workspace.id), newer)
                    XCTAssertGreaterThan(saved.revisions.workingRevision, committed.revisions.workingRevision)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    XCTAssertEqual(
                        manager.workspaceSaveDiagnosticsForTesting(workspaceID: fixture.workspace.id).attemptCount,
                        1,
                        "Joining the predecessor needs one recaptured serialization attempt"
                    )
                    XCTAssertFalse(fixture.bridge.hasActiveSubscriptionForTesting)
                    XCTAssertEqual(fixture.bridge.projectionObservationStateForTesting.generation, generation)
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
                } catch {
                    await responseGate.open()
                    await publication.value
                    if let successorSave { _ = await successorSave.result }
                    throw error
                }
            }
        }

        func testEarlyOwnWorkingEventPreservesNewerLocalEditBeforeCommandResponse() async throws {
            let commandEntered = expectation(description: "own command held before authority execution")
            let authorityCommitted = expectation(description: "own event published before command response")
            let executeGate = WorkspaceDeleteSuspensionGate()
            let responseGate = WorkspaceDeleteSuspensionGate()
            let counter = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                let store = client.store
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command else { return }
                    guard await counter.increment() == 1 else { return }
                    commandEntered.fulfill()
                    await executeGate.wait()
                    // Execute the exact real envelope once; the client's later execution must
                    // deduplicate this operation rather than manufacturing a receipt or event.
                    let outcome = await store.execute(envelope)
                    XCTAssertEqual(outcome.disposition, .applied)
                    authorityCommitted.fulfill()
                    await responseGate.wait()
                }
            }) { fixture in
                let manager = fixture.manager
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[index].composeTabs[0].promptText = "Submitted working edit"
                manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                let submitted = manager.workspaces[index]
                let publication = Task { await manager.debugPublishWorkingDocumentToDomainAuthority(submitted) }
                do {
                    try await self.awaitSaveCheckpoint(commandEntered)
                    manager.workspaces[index].composeTabs[0].promptText = "Newer local edit before response"
                    manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                    let newer = manager.workspaces[index]
                    let generation = fixture.bridge.projectionObservationStateForTesting.generation
                    await executeGate.open()
                    try await self.awaitSaveCheckpoint(authorityCommitted)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let checkpoint = await fixture.observer.waitForProjection(
                        afterGeneration: generation, through: catalog.publicationSequence
                    )
                    XCTAssertEqual(try XCTUnwrap(checkpoint).application, .selfEchoBaseline)
                    XCTAssertEqual(
                        manager.workspace(withID: fixture.workspace.id),
                        newer,
                        "An early own event must not overwrite a newer local edit"
                    )
                    let committed = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == fixture.workspace.id })
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: committed.document.documentBytes)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, submitted.composeTabs[0].promptText)
                    XCTAssertNotNil(committed.revisions.dirtyRevision)
                    await responseGate.open()
                    await publication.value
                    XCTAssertEqual(manager.workspace(withID: fixture.workspace.id), newer)
                    _ = try await manager.saveWorkspaceToFileAsync(newer)
                    let final = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let saved = try XCTUnwrap(final)
                    let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: saved.document.fileURL))
                    XCTAssertEqual(disk.composeTabs[0].promptText, newer.composeTabs[0].promptText)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
                } catch {
                    await executeGate.open()
                    await responseGate.open()
                    await publication.value
                    throw error
                }
            }
        }

        func testSameBaselineFullProjectionInvalidatesPendingWholeModelReceipt() async throws {
            let commandEntered = expectation(description: "own publication held before same-baseline projection")
            let executeGate = WorkspaceDeleteSuspensionGate()
            let counter = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command else { return }
                    guard await counter.increment() == 1 else { return }
                    commandEntered.fulfill()
                    await executeGate.wait()
                }
            }) { fixture in
                let manager = fixture.manager
                await fixture.bridge.stopAndJoinForTesting()
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                let baseline = manager.workspaces[index]
                let diskBefore = try Data(contentsOf: manager.workspaceFileURL(for: baseline))
                manager.workspaces[index].composeTabs[0].promptText = "Pending whole-model edit"
                manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                let submitted = manager.workspaces[index]
                let version = manager.debugStateVersionForWorkspace(fixture.workspace.id)
                let publication = Task { await manager.debugPublishWorkingDocumentToDomainAuthority(submitted) }
                do {
                    try await self.awaitSaveCheckpoint(commandEntered)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let decoded = try catalog.workspaces.map {
                        try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                            documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL
                        )
                    }
                    let receipt = manager.applyDomainWorkspaceCatalog(
                        catalog, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt
                    XCTAssertEqual(try XCTUnwrap(receipt).kind, .full)
                    XCTAssertEqual(manager.workspace(withID: fixture.workspace.id), baseline)
                    XCTAssertEqual(
                        manager.debugStateVersionForWorkspace(fixture.workspace.id),
                        version,
                        "Full adoption can replace bytes without changing the local dirty counter"
                    )
                    await executeGate.open()
                    await publication.value
                    let committedValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let committed = try XCTUnwrap(committedValue)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: committed.document.documentBytes)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, submitted.composeTabs[0].promptText)
                    XCTAssertNotNil(committed.revisions.dirtyRevision)
                    XCTAssertEqual(manager.workspace(withID: fixture.workspace.id), baseline)

                    do {
                        _ = try await manager.saveWorkspaceToFileAsync(baseline)
                        XCTFail("A late receipt from the replaced adoption generation must not authorize the baseline model")
                    } catch {}
                    let afterValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let after = try XCTUnwrap(afterValue)
                    XCTAssertEqual(after.document.documentBytes, committed.document.documentBytes)
                    XCTAssertEqual(after.revisions, committed.revisions)
                    XCTAssertEqual(after.contexts, committed.contexts)
                    XCTAssertEqual(try Data(contentsOf: committed.document.fileURL), diskBefore)
                } catch {
                    await executeGate.open()
                    await publication.value
                    throw error
                }
            }
        }

        private func awaitSaveCheckpoint(_ expectation: XCTestExpectation) async throws {
            let reached = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
            XCTAssertEqual(reached, .completed)
            guard reached == .completed else { throw SaveInterleavingFailure.checkpointTimedOut }
        }

        func testExplicitProposalReceiptCannotAuthorizeUnrepresentedLocalDescendant() async throws {
            let commandEntered = expectation(description: "explicit proposal held before authority execution")
            let executeGate = WorkspaceDeleteSuspensionGate()
            let counter = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command else { return }
                    guard await counter.increment() == 1 else { return }
                    commandEntered.fulfill()
                    await executeGate.wait()
                }
            }) { fixture in
                let manager = fixture.manager
                await fixture.bridge.stopAndJoinForTesting()
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                let baseline = manager.workspaces[index]
                var proposal = baseline
                // Keep the file path unchanged so rejection must come from model provenance,
                // rather than a workspace rename independently changing its destination.
                proposal.composeTabs[0].name = "Explicit tab rename"
                let directSave = Task { try await manager.saveWorkspaceToFileAsync(proposal) }
                do {
                    try await self.awaitSaveCheckpoint(commandEntered)
                    manager.workspaces[index].composeTabs[0].promptText = "Unrelated local draft after submission"
                    manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                    let retained = manager.workspaces[index]
                    await executeGate.open()
                    let url = try await directSave.value
                    let savedValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                    let saved = try XCTUnwrap(savedValue)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                    XCTAssertEqual(url, saved.document.fileURL)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    XCTAssertEqual(canonical.composeTabs[0].name, proposal.composeTabs[0].name)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, baseline.composeTabs[0].promptText)
                    XCTAssertEqual(manager.workspace(withID: fixture.workspace.id), retained)
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)

                    do {
                        _ = try await manager.saveWorkspaceToFileAsync(retained)
                        XCTFail("The unrepresented explicit proposal must not authorize its retained local predecessor")
                    } catch {}
                    XCTAssertEqual(manager.workspace(withID: fixture.workspace.id), retained)
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
                } catch {
                    await executeGate.open()
                    _ = await directSave.result
                    throw error
                }
            }
        }

        func testStaleCapturedPublicationDoesNotRefreshCatalogAfterNewerFullAdoption() async throws {
            let captured = expectation(description: "coalesced publisher captured its old full-document baseline")
            let finished = expectation(description: "stale captured publication returned")
            let captureGate = WorkspaceDeleteSuspensionGate()
            let commands = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command else { return }
                    _ = await commands.increment()
                }
            }) { fixture in
                let manager = fixture.manager
                await fixture.bridge.stopAndJoinForTesting()
                let initialIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[initialIndex].composeTabs[0].promptText = "Pending coalesced local edit"
                manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
                let old = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                let oldBaseline = manager.debugDomainAuthorityBaseline(for: old.id)
                var refreshRequests: [Bool] = []
                manager.installDomainCatalogRefresh(request: { refreshRequests.append($0) }, cancel: {})
                manager.workingPublicationDidCaptureForTesting = { id in
                    guard id == old.id else { return }
                    captured.fulfill()
                    await captureGate.wait()
                }
                defer {
                    manager.workingPublicationDidCaptureForTesting = nil
                    manager.installDomainCatalogRefresh(request: { _ in }, cancel: {})
                }
                let publication = Task {
                    defer { finished.fulfill() }
                    await manager.debugPublishWorkingDocumentToDomainAuthority(old)
                }
                do {
                    try await self.awaitSaveCheckpoint(captured)
                    let restored = try await self.restoreArchivedTabRemotely(in: fixture)
                    XCTAssertGreaterThan(restored.revisions.workingRevision, try XCTUnwrap(oldBaseline.revisions).workingRevision)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let decoded = try catalog.workspaces.map { try manager.decodeDomainWorkspaceCatalogRecord($0) }
                    let receipt = manager.applyDomainWorkspaceCatalog(
                        catalog, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    ).receipt
                    XCTAssertEqual(try XCTUnwrap(receipt).kind, .full)
                    XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: old.id).revisions, restored.revisions)
                    XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: old.id).digest, restored.document.contentDigest)
                    XCTAssertTrue(manager.hasAdoptedFullDocumentBaseline(workspaceID: old.id, contentDigest: restored.document.contentDigest))
                    let adopted = try XCTUnwrap(manager.workspace(withID: old.id))
                    XCTAssertNotEqual(adopted.composeTabs[0].promptText, old.composeTabs[0].promptText)
                    XCTAssertTrue(adopted.composeTabs.contains { $0.id == fixture.restoredTab.id })
                    XCTAssertFalse(adopted.stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
                    XCTAssertNil(manager.domainWorkspaceAuthorityIssue)

                    // The captured publisher must reach its provenance refusal after the real
                    // full projection, without sending an authority command or requesting a scan.
                    manager.workingPublicationDidCaptureForTesting = nil
                    await captureGate.open()
                    try await self.awaitSaveCheckpoint(finished)
                    await publication.value
                    let refusedCommandCount = await commands.value
                    XCTAssertEqual(refusedCommandCount, 0)
                    XCTAssertEqual(refreshRequests, [])
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .commandFailure)
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.operation, "working_commit")
                    XCTAssertEqual(manager.workspace(withID: old.id), adopted)
                    try await self.assertCanonicalAndDiskRemain(restored, in: fixture)

                    // Keep the bridge stopped: the existing newer witness itself must authorize
                    // the next current-model save, with no intervening adoption or reload.
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == old.id })
                    manager.workspaces[index].composeTabs[0].promptText = "Legitimate edit after stale publication refusal"
                    manager.markWorkspaceDirty(workspaceID: old.id)
                    let current = manager.workspaces[index]
                    let url = try await manager.saveWorkspaceToFileAsync(current)
                    let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(old.id)
                    let saved = try XCTUnwrap(snapshot)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                    let savedCommandCount = await commands.value
                    XCTAssertEqual(savedCommandCount, 1)
                    XCTAssertEqual(refreshRequests, [])
                    XCTAssertEqual(url, saved.document.fileURL)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, current.composeTabs[0].promptText)
                    XCTAssertTrue(canonical.composeTabs.contains { $0.id == fixture.restoredTab.id })
                    XCTAssertFalse(canonical.stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
                } catch {
                    manager.workingPublicationDidCaptureForTesting = nil
                    await captureGate.open()
                    await publication.value
                    throw error
                }
            }
        }

        func testRejectedPublicationCannotAuthorizeASecondStalePublication() async throws {
            try await assertRejectedPublicationCannotAuthorizeStaleWrite(useOrdinarySave: false)
        }

        func testRejectedPublicationCannotAuthorizeAnOrdinaryStaleSave() async throws {
            try await assertRejectedPublicationCannotAuthorizeStaleWrite(useOrdinarySave: true)
        }

        private func assertRejectedPublicationCannotAuthorizeStaleWrite(useOrdinarySave: Bool) async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let old = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                let baseline = manager.debugDomainAuthorityBaseline(for: old.id)
                await fixture.bridge.stopAndJoinForTesting()
                var refreshRequests: [Bool] = []
                manager.installDomainCatalogRefresh(request: { refreshRequests.append($0) }, cancel: {})
                defer { manager.installDomainCatalogRefresh(request: { _ in }, cancel: {}) }
                let restored = try await self.restoreArchivedTabRemotely(in: fixture)
                XCTAssertGreaterThan(restored.revisions.workingRevision, try XCTUnwrap(baseline.revisions).workingRevision)

                // The real first publication conflicts. Its outcome advances observed authority
                // metadata while the stopped presentation bridge leaves the local bytes old.
                await manager.debugPublishWorkingDocumentToDomainAuthority(old)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .commandFailure)
                XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.operation, "working_commit")
                XCTAssertEqual(manager.workspace(withID: old.id), old)
                XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: old.id).revisions, restored.revisions)
                XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: old.id).digest, restored.document.contentDigest)
                XCTAssertEqual(refreshRequests, [])
                try await self.assertCanonicalAndDiskRemain(restored, in: fixture)

                if useOrdinarySave {
                    do {
                        _ = try await manager.saveWorkspaceToFileAsync(old)
                        XCTFail("Conflict metadata must not authorize saving the unprojected old model")
                    } catch {}
                } else {
                    await manager.debugPublishWorkingDocumentToDomainAuthority(old)
                    XCTAssertEqual(manager.domainWorkspaceAuthorityIssue?.kind, .commandFailure)
                }
                XCTAssertEqual(manager.workspace(withID: old.id), old)
                XCTAssertEqual(refreshRequests, [false], "Unadopted conflict metadata still needs one full-adoption request")
                try await self.assertCanonicalAndDiskRemain(restored, in: fixture)
                try await self.assertFullProjectionReauthorizesLocalSave(in: fixture)
            }
        }

        func testRootOnlySuccessCannotAuthorizeSavingUnprojectedSessionState() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let old = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                await fixture.bridge.stopAndJoinForTesting()
                let restored = try await self.restoreArchivedTabRemotely(in: fixture)
                let root = self.storageRoot.appendingPathComponent("root-only-edit", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

                // A root edit owns only roots; its actual success must retain canonical session
                // state without claiming that the old local session fields have been projected.
                try await manager.addFolder(root, to: old)
                let rootSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(old.id)
                let rooted = try XCTUnwrap(rootSnapshot)
                let rootedModel = try JSONDecoder().decode(WorkspaceModel.self, from: rooted.document.documentBytes)
                let local = try XCTUnwrap(manager.workspace(withID: old.id))
                XCTAssertGreaterThan(rooted.revisions.workingRevision, restored.revisions.workingRevision)
                XCTAssertEqual(rootedModel.repoPaths, [root.path])
                XCTAssertEqual(local.repoPaths, rootedModel.repoPaths)
                XCTAssertTrue(rootedModel.composeTabs.contains { $0.id == fixture.restoredTab.id })
                XCTAssertFalse(rootedModel.stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
                XCTAssertFalse(local.composeTabs.contains { $0.id == fixture.restoredTab.id })
                XCTAssertTrue(local.stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
                XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: old.id).revisions, rooted.revisions)
                XCTAssertEqual(manager.debugDomainAuthorityBaseline(for: old.id).digest, rooted.document.contentDigest)
                try await self.assertCanonicalAndDiskRemain(rooted, in: fixture)

                do {
                    _ = try await manager.saveWorkspaceToFileAsync(local)
                    XCTFail("A root-only receipt must not authorize overwriting unprojected session fields")
                } catch {}
                XCTAssertEqual(manager.workspace(withID: old.id), local)
                try await self.assertCanonicalAndDiskRemain(rooted, in: fixture)
                try await self.assertFullProjectionReauthorizesLocalSave(in: fixture)
            }
        }

        private func restoreArchivedTabRemotely(in fixture: ProjectionSaveFixture) async throws -> DomainWorkspaceSnapshot {
            let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
            let before = try XCTUnwrap(snapshot)
            var restored = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
            let stash = try XCTUnwrap(restored.stashedTabs.first { $0.tab.id == fixture.restoredTab.id })
            restored.stashedTabs.removeAll { $0.id == stash.id }
            restored.composeTabs.append(stash.tab)
            let author = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -758)
            let result = try await author.saveFailClosed(
                restored, fileURL: before.document.fileURL,
                expectedWorkspaceRevision: before.revisions.workingRevision,
                expectedContentDigest: before.document.contentDigest
            )
            XCTAssertEqual(result.working?.disposition, .applied)
            XCTAssertEqual(result.saved?.disposition, .applied)
            let after = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
            return try XCTUnwrap(after)
        }

        private func assertCanonicalAndDiskRemain(
            _ expected: DomainWorkspaceSnapshot,
            in fixture: ProjectionSaveFixture
        ) async throws {
            let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(expected.document.workspaceID)
            let actual = try XCTUnwrap(snapshot)
            XCTAssertEqual(actual.document.documentBytes, expected.document.documentBytes)
            XCTAssertEqual(actual.revisions, expected.revisions)
            XCTAssertEqual(actual.contexts, expected.contexts)
            let disk = try Data(contentsOf: expected.document.fileURL)
            XCTAssertEqual(DomainContentDigest.sha256(disk), expected.document.contentDigest)
        }

        private func assertFullProjectionReauthorizesLocalSave(in fixture: ProjectionSaveFixture) async throws {
            let generation = fixture.bridge.projectionObservationStateForTesting.generation
            let catalog = await fixture.runtime.workspaceStore.snapshot()
            fixture.bridge.start()
            let checkpoint = await fixture.observer.waitForProjection(
                afterGeneration: generation, through: catalog.publicationSequence, requireCatalogApplication: true
            )
            XCTAssertEqual(try XCTUnwrap(checkpoint).catalogReceipt?.kind, .full)
            let index = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
            XCTAssertTrue(fixture.manager.workspaces[index].composeTabs.contains { $0.id == fixture.restoredTab.id })
            XCTAssertFalse(fixture.manager.workspaces[index].stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
            fixture.manager.workspaces[index].composeTabs[0].promptText = "Local edit after real full projection"
            fixture.manager.markWorkspaceDirty(workspaceID: fixture.workspace.id)
            let local = fixture.manager.workspaces[index]
            let url = try await fixture.manager.saveWorkspaceToFileAsync(local)
            let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
            let after = try XCTUnwrap(snapshot)
            XCTAssertEqual(url, after.document.fileURL)
            XCTAssertNil(after.revisions.dirtyRevision)
            let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
            XCTAssertEqual(canonical.composeTabs[0].promptText, local.composeTabs[0].promptText)
            XCTAssertTrue(canonical.composeTabs.contains { $0.id == fixture.restoredTab.id })
            XCTAssertFalse(canonical.stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
            try await assertCanonicalAndDiskRemain(after, in: fixture)
        }

        func testExplicitProposalFailsWhenRestoredProjectionSupersedesItsCapture() async throws {
            try await assertSaveAfterRestoredProjection(explicitProposal: true)
        }

        func testCurrentModelSaveRejectsStaleLocalOverlayAfterAuthorityAdvance() async throws {
            try await assertSaveAfterRestoredProjection(explicitProposal: false, retainStaleLocalOverlay: true)
        }

        private func assertSaveAfterRestoredProjection(
            explicitProposal: Bool,
            retainStaleLocalOverlay: Bool = false
        ) async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let observed = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                var proposal = observed
                if explicitProposal { proposal.composeTabs[0].name = "Uncommitted explicit rename" }
                let version = manager.debugStateVersionForWorkspace(observed.id)
                let snapshotCaptured = self.expectation(description: "old archived save captured authority")
                let gate = WorkspaceDeleteSuspensionGate()
                manager.setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting { id in
                    guard id == observed.id else { return }
                    snapshotCaptured.fulfill()
                    await gate.wait()
                }
                let save = Task { try await manager.saveWorkspaceToFileAsync(proposal) }
                do {
                    let reached = await XCTWaiter.fulfillment(of: [snapshotCaptured], timeout: 5)
                    XCTAssertEqual(reached, .completed)
                    guard reached == .completed else { throw SaveInterleavingFailure.checkpointTimedOut }

                    let before = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(observed.id)
                    let baseline = try XCTUnwrap(before)
                    var restored = try JSONDecoder().decode(WorkspaceModel.self, from: baseline.document.documentBytes)
                    let stash = try XCTUnwrap(restored.stashedTabs.first { $0.tab.id == fixture.restoredTab.id })
                    restored.stashedTabs.removeAll { $0.id == stash.id }
                    restored.composeTabs.append(stash.tab)
                    // Working and saved events can produce full then metadata receipts. Keep
                    // the actual target adoption evidence before the latest checkpoint advances.
                    let observation = fixture.bridge.projectionObservationStateForTesting
                    var fullProjectionEvidence: [(revision: UInt64, digest: String)] = []
                    let projectionToken = fixture.bridge.projectionObservationPublisherForTesting.sink { event in
                        guard case let .applied(checkpoint) = event,
                              checkpoint.runID == observation.runID,
                              checkpoint.generation > observation.generation,
                              checkpoint.catalogReceipt?.kind == .full,
                              let projected = manager.workspace(withID: observed.id),
                              projected.composeTabs.map(\.id) == restored.composeTabs.map(\.id),
                              !projected.stashedTabs.contains(where: { $0.tab.id == fixture.restoredTab.id })
                        else { return }
                        let baseline = manager.debugDomainAuthorityBaseline(for: observed.id)
                        if let revision = baseline.revisions?.workingRevision, let digest = baseline.digest {
                            fullProjectionEvidence.append((revision, digest))
                        }
                    }
                    defer { projectionToken.cancel() }
                    let author = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -758)
                    let remote = try await author.saveFailClosed(
                        restored, fileURL: baseline.document.fileURL,
                        expectedWorkspaceRevision: baseline.revisions.workingRevision,
                        expectedContentDigest: baseline.document.contentDigest
                    )
                    XCTAssertEqual(remote.working?.disposition, .applied)
                    XCTAssertEqual(remote.saved?.disposition, .applied)
                    let restoredSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(observed.id)
                    let accepted = try XCTUnwrap(restoredSnapshot)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let checkpoint = await fixture.observer.waitForProjection(
                        afterGeneration: observation.generation, through: catalog.publicationSequence, requireCatalogApplication: true
                    )
                    _ = try XCTUnwrap(checkpoint)
                    XCTAssertTrue(fullProjectionEvidence.contains {
                        $0.revision == accepted.revisions.workingRevision && $0.digest == accepted.document.contentDigest
                    }, "The restored target must have been adopted by an accepted full projection")
                    XCTAssertEqual(manager.workspace(withID: observed.id)?.composeTabs.map(\.id), restored.composeTabs.map(\.id))
                    XCTAssertEqual(
                        manager.debugStateVersionForWorkspace(observed.id),
                        version,
                        "A canonical projection changes bytes without bumping local dirty tracking"
                    )

                    var retainedOverlay: WorkspaceModel?
                    if retainStaleLocalOverlay {
                        XCTAssertNotEqual(accepted.revisions.workingRevision, baseline.revisions.workingRevision)
                        XCTAssertNotEqual(accepted.document.contentDigest, baseline.document.contentDigest)
                        // Model an unrelated local edit retaining the old archived carrier after
                        // the real projection has advanced the manager's authority baseline.
                        var overlay = observed
                        overlay.composeTabs[0].promptText = "Unrelated local draft"
                        let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == observed.id })
                        manager.workspaces[index] = overlay
                        manager.markWorkspaceDirty(workspaceID: observed.id)
                        retainedOverlay = overlay
                        XCTAssertNotEqual(overlay, observed)
                    }

                    manager.setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting(nil)
                    await gate.open()
                    let result = await save.result
                    if explicitProposal || retainStaleLocalOverlay {
                        if case .success = result { XCTFail("A stale proposal or local overlay must not report a successful save") }
                    } else {
                        XCTAssertEqual(try result.get(), baseline.document.fileURL)
                    }

                    // No compensating save or flush: these are the bytes left by the returned save.
                    let afterSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(observed.id)
                    let after = try XCTUnwrap(afterSnapshot)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
                    let diskBytes = try Data(contentsOf: baseline.document.fileURL)
                    let disk = try JSONDecoder().decode(WorkspaceModel.self, from: diskBytes)
                    var restoredModels = [canonical, disk]
                    if let retainedOverlay {
                        XCTAssertEqual(
                            manager.workspace(withID: observed.id),
                            retainedOverlay,
                            "Refusing the stale save must preserve the unrelated local edit"
                        )
                    } else {
                        try restoredModels.append(XCTUnwrap(manager.workspace(withID: observed.id)))
                    }
                    for workspace in restoredModels {
                        XCTAssertTrue(workspace.composeTabs.contains { $0.id == fixture.restoredTab.id })
                        XCTAssertFalse(workspace.stashedTabs.contains { $0.tab.id == fixture.restoredTab.id })
                        XCTAssertEqual(workspace.composeTabs.first?.name, observed.composeTabs.first?.name)
                        XCTAssertEqual(workspace.composeTabs.first?.promptText, observed.composeTabs.first?.promptText)
                    }
                    XCTAssertEqual(after.revisions, accepted.revisions, "The old save must not create a new removal revision")
                    XCTAssertEqual(after.contexts, accepted.contexts, "The restored context must not acquire a new tombstone")
                    XCTAssertEqual(DomainContentDigest.sha256(diskBytes), after.document.contentDigest)
                } catch {
                    manager.setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting(nil)
                    await gate.open()
                    _ = await save.result
                    throw error
                }
            }
        }

        func testSnapshotHideSurvivesPeerSaveThatWinsRevisionCheck() async throws {
            let entered = expectation(description: "snapshot hide submitted against the initial revision")
            let gate = WorkspaceDeleteSuspensionGate()
            let counter = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command, await counter.increment() == 1 else { return }
                    entered.fulfill()
                    await gate.wait()
                }
            }) { fixture in
                let manager = fixture.manager
                self.installCatalogRefresh(for: manager, bridge: fixture.bridge)
                let initial = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                let initialSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                let before = try XCTUnwrap(initialSnapshot)
                let hide = Task { try await manager.setWorkspaceHiddenFromSnapshot(initial, hidden: true) }
                let peer: DomainWorkspaceSnapshot
                do {
                    try await self.awaitSaveCheckpoint(entered)
                    peer = try await self.restoreArchivedTabRemotely(in: fixture)
                    XCTAssertGreaterThan(peer.revisions.workingRevision, before.revisions.workingRevision)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let checkpoint = await fixture.observer.waitForProjection(
                        afterGeneration: 0, through: catalog.publicationSequence, requireCatalogApplication: true
                    )
                    _ = try XCTUnwrap(checkpoint)
                    XCTAssertTrue(try XCTUnwrap(manager.workspace(withID: initial.id)).composeTabs.contains { $0.id == fixture.restoredTab.id })
                    XCTAssertFalse(try XCTUnwrap(manager.workspace(withID: initial.id)).isHiddenInMenus)
                } catch {
                    hide.cancel()
                    await gate.open()
                    _ = await hide.result
                    throw error
                }
                await gate.open()
                let returned = try await hide.value
                XCTAssertTrue(returned.isHiddenInMenus)
                XCTAssertTrue(returned.composeTabs.contains { $0.id == fixture.restoredTab.id })
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                let final = try XCTUnwrap(snapshot)
                XCTAssertNil(final.revisions.dirtyRevision)
                var expected = try JSONDecoder().decode(WorkspaceModel.self, from: peer.document.documentBytes)
                expected.isHiddenInMenus = true
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: final.document.documentBytes)
                expected.dateModified = canonical.dateModified
                XCTAssertEqual(canonical, expected)
                try await self.assertCanonicalAndDiskRemain(final, in: fixture)
            }
        }

        func testFieldSurvivesSameDigestReinstallWhileParked() async throws {
            try await withProjectionSaveFixture { fixture in
                await fixture.bridge.stopAndJoinForTesting()
                let manager = fixture.manager
                let initial = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                let initialSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                let before = try XCTUnwrap(initialSnapshot)
                let digest = before.document.contentDigest
                let generation = manager.adoptedFullDocumentGeneration(workspaceID: initial.id, contentDigest: digest)
                _ = try XCTUnwrap(generation)
                let prepared = self.expectation(description: "snapshot hide prepared")
                let gate = WorkspaceDeleteSuspensionGate()
                let counter = WorkspaceSavePreparationCounter()
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, _ in
                    guard id == initial.id, await counter.increment() == 1 else { return }
                    prepared.fulfill()
                    await gate.wait()
                }
                defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
                let hide = Task { try await manager.setWorkspaceHiddenFromSnapshot(initial, hidden: true) }
                do {
                    try await self.awaitSaveCheckpoint(prepared)
                    XCTAssertTrue(try XCTUnwrap(manager.workspace(withID: initial.id)).isHiddenInMenus)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let decoded = try catalog.workspaces.map {
                        try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                            documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL
                        )
                    }
                    let result = manager.applyDomainWorkspaceCatalog(
                        catalog, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    )
                    XCTAssertEqual(try XCTUnwrap(result.receipt).kind, .full)
                    XCTAssertEqual(manager.workspace(withID: initial.id), initial)
                    let reinstalled = manager.adoptedFullDocumentGeneration(workspaceID: initial.id, contentDigest: digest)
                    XCTAssertGreaterThan(try XCTUnwrap(reinstalled), try XCTUnwrap(generation))
                    try await self.assertCanonicalAndDiskRemain(before, in: fixture)
                } catch {
                    hide.cancel()
                    await gate.open()
                    _ = await hide.result
                    throw error
                }
                await gate.open()
                let returned = try await hide.value
                XCTAssertTrue(returned.isHiddenInMenus)
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                let final = try XCTUnwrap(snapshot)
                XCTAssertNil(final.revisions.dirtyRevision)
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: final.document.documentBytes)
                var expected = initial
                expected.isHiddenInMenus = true
                expected.dateModified = canonical.dateModified
                XCTAssertEqual(canonical, expected)
                try await self.assertCanonicalAndDiskRemain(final, in: fixture)
            }
        }

        func testParkedRenameDoesNotReplacePeerRename() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let initial = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                let prepared = self.expectation(description: "older rename prepared")
                let gate = WorkspaceDeleteSuspensionGate()
                let counter = WorkspaceSavePreparationCounter()
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, _ in
                    guard id == initial.id, await counter.increment() == 1 else { return }
                    prepared.fulfill()
                    await gate.wait()
                }
                defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
                manager.renameWorkspace(initial, newName: "Older rename")

                let peer: DomainWorkspaceSnapshot
                do {
                    try await self.awaitSaveCheckpoint(prepared)
                    let beforeSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                    let before = try XCTUnwrap(beforeSnapshot)
                    var proposal = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
                    proposal.name = "Peer rename"
                    let author = DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: -758)
                    let saved = try await author.saveFailClosed(
                        proposal, fileURL: before.document.fileURL,
                        expectedWorkspaceRevision: before.revisions.workingRevision,
                        expectedContentDigest: before.document.contentDigest
                    )
                    XCTAssertEqual(saved.saved?.disposition, .applied)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    peer = try XCTUnwrap(catalog.workspaces.first { $0.document.workspaceID == initial.id })
                    let checkpoint = await fixture.observer.waitForProjection(
                        afterGeneration: 0, through: catalog.publicationSequence, requireCatalogApplication: true
                    )
                    _ = try XCTUnwrap(checkpoint)
                    XCTAssertEqual(manager.workspace(withID: initial.id)?.name, proposal.name)
                } catch {
                    await gate.open()
                    try await self.waitForRenameToFinish(in: manager, workspaceID: initial.id)
                    throw error
                }
                await gate.open()
                try await self.waitForRenameToFinish(in: manager, workspaceID: initial.id)
                XCTAssertEqual(manager.workspace(withID: initial.id)?.name, "Peer rename")
                try await self.assertCanonicalAndDiskRemain(peer, in: fixture)
            }
        }

        private func waitForRenameToFinish(in manager: WorkspaceManagerViewModel, workspaceID: UUID) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while manager.hasPendingWorkspaceRenameIntentForTesting(workspaceID: workspaceID) {
                guard clock.now < deadline else {
                    XCTFail("The rename did not finish")
                    throw SaveInterleavingFailure.checkpointTimedOut
                }
                try await clock.sleep(for: .milliseconds(10))
            }
        }

        func testThirtyFiveWindowsConvergeOnConcurrentMetadataChanges() async throws {
            let clock = ContinuousClock()
            let start = clock.now
            let windowsPerWorkspace = 7
            let workspaces = try (0 ..< 5).map { index in
                let tab = ComposeTabState(name: "Current tab", promptText: "Initial prompt \(index)")
                let workspace = WorkspaceModel(
                    name: "Scale \(index)", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id
                )
                try writeWorkspace(workspace)
                return workspace
            }
            try writeLegacyIndex(workspaces)
            let runtime = try await makeRuntime(profileIdentifier: "workspace-metadata-scale")
            var windows: [(
                manager: WorkspaceManagerViewModel,
                bridge: DomainWorkspacePresentationBridge,
                observer: DomainWorkspaceProjectionObserver
            )] = []
            do {
                let deadline = start.advanced(by: .seconds(10))
                for index in 0 ..< workspaces.count * windowsPerWorkspace {
                    let windowID = -2000 - index
                    let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: windowID)
                    let manager = makeManager(windowID: windowID, domainWorkspaceAuthorityClient: client)
                    let bridge = DomainWorkspacePresentationBridge(workspaceManager: manager, client: client)
                    let observer = DomainWorkspaceProjectionObserver(bridge: bridge)
                    installCatalogRefresh(for: manager, bridge: bridge)
                    windows.append((manager, bridge, observer))
                }
                while windows.contains(where: { !$0.manager.isInitialized || $0.manager.isSwitchingWorkspace }) {
                    guard clock.now < deadline else {
                        XCTFail("Windows did not initialize before the 10-second deadline")
                        throw SaveInterleavingFailure.checkpointTimedOut
                    }
                    try await clock.sleep(for: .milliseconds(10))
                }
                for window in windows {
                    window.bridge.start()
                }
                let initial = await runtime.workspaceStore.snapshot().publicationSequence
                for (index, window) in windows.enumerated() {
                    let checkpoint = await window.observer.waitForProjection(
                        afterGeneration: 0, through: initial, requireCatalogApplication: true,
                        timeout: max(.zero, clock.now.duration(to: deadline))
                    )
                    _ = try XCTUnwrap(checkpoint, "Window \(index) did not adopt the initial catalog")
                }
                let setup = clock.now - start
                for (offset, workspace) in workspaces.enumerated() {
                    let base = offset * windowsPerWorkspace
                    let renamer = windows[base].manager
                    let hider = windows[base + 1].manager
                    try renamer.renameWorkspace(XCTUnwrap(renamer.workspace(withID: workspace.id)), newName: "Renamed \(offset)")
                    try hider.setWorkspaceHidden(XCTUnwrap(hider.workspace(withID: workspace.id)), hidden: true)
                }
                while workspaces.enumerated().contains(where: { offset, workspace in
                    let base = offset * windowsPerWorkspace
                    return windows[base].manager.hasPendingWorkspaceRenameIntentForTesting(workspaceID: workspace.id)
                        || windows[base + 1].manager.hasPendingWorkspaceHiddenIntentForTesting(workspaceID: workspace.id)
                }) {
                    guard clock.now < deadline else {
                        XCTFail("Metadata saves did not finish before the 10-second deadline")
                        throw SaveInterleavingFailure.checkpointTimedOut
                    }
                    try await clock.sleep(for: .milliseconds(10))
                }
                let final = await runtime.workspaceStore.snapshot().publicationSequence
                for (index, window) in windows.enumerated() {
                    let checkpoint = await window.observer.waitForProjection(
                        afterGeneration: 0, through: final, timeout: max(.zero, clock.now.duration(to: deadline))
                    )
                    _ = try XCTUnwrap(checkpoint, "Window \(index) did not observe the final publication")
                }
                for (offset, workspace) in workspaces.enumerated() {
                    let snapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
                    let saved = try XCTUnwrap(snapshot)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    XCTAssertEqual(try DomainContentDigest.sha256(Data(contentsOf: saved.document.fileURL)), saved.document.contentDigest)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                    XCTAssertEqual(canonical.name, "Renamed \(offset)")
                    XCTAssertTrue(canonical.isHiddenInMenus)
                    XCTAssertEqual(canonical.composeTabs.first?.promptText, "Initial prompt \(offset)")
                    for (index, window) in windows.enumerated() {
                        let local = try XCTUnwrap(window.manager.workspace(withID: workspace.id))
                        XCTAssertEqual(local.name, canonical.name, "Window \(index) name diverged")
                        XCTAssertEqual(local.isHiddenInMenus, canonical.isHiddenInMenus, "Window \(index) visibility diverged")
                        XCTAssertEqual(local.composeTabs, canonical.composeTabs, "Window \(index) tabs diverged")
                    }
                }
                let elapsed = clock.now - start
                print("35-window metadata saves: \(elapsed) (setup \(setup), saves and convergence \(elapsed - setup))")
                XCTAssertLessThan(elapsed, .seconds(10))
            } catch {
                await stopScaleFixture(windows.map(\.bridge), runtime: runtime)
                throw error
            }
            await stopScaleFixture(windows.map(\.bridge), runtime: runtime)
        }

        private func installCatalogRefresh(
            for manager: WorkspaceManagerViewModel,
            bridge: DomainWorkspacePresentationBridge
        ) {
            manager.installDomainCatalogRefresh(
                request: { [weak bridge] in bridge?.requestCatalogRefresh(isRetry: $0) },
                cancel: { [weak bridge] in bridge?.cancelCatalogRefresh() },
                awaitRefresh: { [weak bridge] in await bridge?.refreshForAgentAdmission() ?? false }
            )
        }

        private func stopScaleFixture(_ bridges: [DomainWorkspacePresentationBridge], runtime: MCPDomainRuntime) async {
            for bridge in bridges {
                await bridge.stopAndJoinForTesting()
            }
            _ = await runtime.shutdown()
        }

        func testWorkspaceMetadataSaveRebasesAfterPeerProjection() async throws {
            enum Edit: CaseIterable { case rename, hide, color }
            for edit in Edit.allCases {
                try await withProjectionSaveFixture { fixture in
                    let manager = fixture.manager
                    let initial = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                    let prepared = expectation(description: "metadata save prepared")
                    let finished = expectation(description: "metadata save finished")
                    let gate = WorkspaceDeleteSuspensionGate()
                    manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, remaining in
                        guard id == initial.id, remaining == 1 else { return }
                        prepared.fulfill()
                        await gate.wait()
                    }
                    let notifications = NotificationCenter.default.publisher(for: .workspaceListDidChange)
                        .filter { $0.userInfo?["managerID"] is UUID }
                        .first()
                        .sink { _ in finished.fulfill() }
                    defer {
                        notifications.cancel()
                        manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                        Task { await gate.open() }
                    }
                    switch edit {
                    case .rename: manager.renameWorkspace(initial, newName: "Renamed workspace")
                    case .hide: manager.setWorkspaceHidden(initial, hidden: true)
                    case .color: manager.setWorkspaceColor(initial, color: .teal)
                    }
                    try await self.awaitSaveCheckpoint(prepared)
                    let generation = fixture.bridge.projectionObservationStateForTesting.generation
                    _ = try await self.restoreArchivedTabRemotely(in: fixture)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let checkpoint = await fixture.observer.waitForProjection(
                        afterGeneration: generation, through: catalog.publicationSequence, requireCatalogApplication: true
                    )
                    _ = try XCTUnwrap(checkpoint)
                    let projected = try XCTUnwrap(manager.workspace(withID: initial.id))
                    XCTAssertEqual(projected.name, initial.name)
                    XCTAssertFalse(projected.isHiddenInMenus)
                    XCTAssertTrue(projected.composeTabs.contains { $0.id == fixture.restoredTab.id })

                    await gate.open()
                    try await self.awaitSaveCheckpoint(finished)
                    let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                    let saved = try XCTUnwrap(snapshot)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                    XCTAssertEqual(canonical.name, edit == .rename ? "Renamed workspace" : initial.name)
                    XCTAssertEqual(canonical.isHiddenInMenus, edit == .hide)
                    XCTAssertEqual(canonical.color, edit == .color ? "teal" : initial.color)
                    XCTAssertEqual(canonical.composeTabs, projected.composeTabs)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    XCTAssertEqual(manager.workspace(withID: initial.id)?.name, canonical.name)
                    XCTAssertEqual(manager.workspace(withID: initial.id)?.isHiddenInMenus, canonical.isHiddenInMenus)
                    XCTAssertEqual(manager.workspace(withID: initial.id)?.color, canonical.color)
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
                }
            }
        }

        private func awaitColorSaveCompletion(_ manager: WorkspaceManagerViewModel, workspaceID: UUID) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while manager.hasPendingWorkspaceColorIntentForTesting(workspaceID: workspaceID), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertFalse(manager.hasPendingWorkspaceColorIntentForTesting(workspaceID: workspaceID))
        }

        func testWorkspaceColorJoinsPendingAuthorityCreation() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let bridge = fixture.bridge
                await bridge.stopAndJoinForTesting()
                manager.installDomainCatalogRefresh(
                    request: { _ in }, cancel: {},
                    awaitRefresh: {
                        bridge.start()
                        return await bridge.refreshForAgentAdmission()
                    }
                )
                let entered = expectation(description: "authority creation parked before writing")
                let gate = WorkspaceDeleteSuspensionGate()
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { _, _ in
                    entered.fulfill()
                    await gate.wait()
                }
                defer { manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil }
                let target = manager.createWorkspace(name: "New colored workspace", repoPaths: [])
                do {
                    try await self.awaitSaveCheckpoint(entered)
                    manager.setWorkspaceColor(target, color: .teal)
                } catch {
                    await gate.open()
                    throw error
                }
                await gate.open()
                try await awaitColorSaveCompletion(manager, workspaceID: target.id)
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(target.id)
                let saved = try XCTUnwrap(snapshot)
                let persisted = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                XCTAssertEqual(persisted.color, "teal")
                XCTAssertEqual(saved.document.fileURL, manager.workspaceFileURL(for: target))
                let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: saved.document.fileURL))
                XCTAssertEqual(disk.color, "teal")
                XCTAssertNil(saved.revisions.dirtyRevision)
            }
        }

        func testWorkspaceColorSurvivesSameDigestReinstallation() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let prepared = expectation(description: "colour save prepared")
                let gate = WorkspaceDeleteSuspensionGate()
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, remaining in
                    guard id == fixture.workspace.id, remaining == 1 else { return }
                    prepared.fulfill()
                    await gate.wait()
                }
                try manager.setWorkspaceColor(XCTUnwrap(manager.workspace(withID: fixture.workspace.id)), color: .teal)
                do {
                    try await self.awaitSaveCheckpoint(prepared)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let decoded = try catalog.workspaces.map { try manager.decodeDomainWorkspaceCatalogRecord($0) }
                    let receipt = manager.applyDomainWorkspaceCatalog(
                        catalog, projection: .full(decoded), preferredActiveWorkspaceID: nil, rootMapPolicy: .snapshotMetadata
                    )
                    XCTAssertNil(receipt.rejection)
                    XCTAssertNil(manager.workspace(withID: fixture.workspace.id)?.color, "canonical bytes replaced the optimistic colour")
                } catch {
                    await gate.open()
                    throw error
                }
                await gate.open()
                try await awaitColorSaveCompletion(manager, workspaceID: fixture.workspace.id)
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                let saved = try XCTUnwrap(snapshot)
                let persisted = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                XCTAssertEqual(persisted.color, "teal")
                try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
            }
        }

        func testWorkspaceColorRebasesAfterAuthorityRevisionConflict() async throws {
            let entered = expectation(description: "colour save reached authority before writing")
            let gate = WorkspaceDeleteSuspensionGate()
            let commands = WorkspaceSavePreparationCounter()
            try await withProjectionSaveFixture(configureClient: { client in
                client.commandWillExecuteForTesting = { envelope in
                    guard case .replaceWorkingDocument = envelope.command, await commands.increment() == 1 else { return }
                    entered.fulfill()
                    await gate.wait()
                }
            }) { fixture in
                let manager = fixture.manager
                let bridge = fixture.bridge
                manager.installDomainCatalogRefresh(
                    request: { [weak bridge] in bridge?.requestCatalogRefresh(isRetry: $0) },
                    cancel: { [weak bridge] in bridge?.cancelCatalogRefresh() },
                    awaitRefresh: { [weak bridge] in await bridge?.refreshForAgentAdmission() ?? false }
                )
                let saved = expectation(description: "colour save completed after conflict")
                let changes = NotificationCenter.default.publisher(for: .workspaceListDidChange)
                    .filter { $0.userInfo?["managerID"] is UUID }
                    .first().sink { _ in saved.fulfill() }
                defer { changes.cancel() }
                try manager.setWorkspaceColor(XCTUnwrap(manager.workspace(withID: fixture.workspace.id)), color: .teal)
                do {
                    try await self.awaitSaveCheckpoint(entered)
                    _ = try await self.restoreArchivedTabRemotely(in: fixture)
                } catch {
                    await gate.open()
                    throw error
                }
                await gate.open()
                try await self.awaitSaveCheckpoint(saved)
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspace.id)
                let persisted = try XCTUnwrap(snapshot)
                let model = try JSONDecoder().decode(WorkspaceModel.self, from: persisted.document.documentBytes)
                XCTAssertEqual(model.color, "teal")
                XCTAssertTrue(model.composeTabs.contains { $0.id == fixture.restoredTab.id })
                XCTAssertNil(persisted.revisions.dirtyRevision)
                try await self.assertCanonicalAndDiskRemain(persisted, in: fixture)
            }
        }

        func testReselectingColorRetriesAfterFailedWrite() async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let target = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, _ in
                    guard id == target.id else { return }
                    await MainActor.run {
                        guard let index = manager.workspaces.firstIndex(where: { $0.id == id }) else { return }
                        manager.workspaces[index].dateModified.addTimeInterval(1)
                        manager.markWorkspaceDirty(workspaceID: id)
                    }
                }
                manager.setWorkspaceColor(target, color: .teal)
                try await awaitColorSaveCompletion(manager, workspaceID: target.id)
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                let before = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(target.id)
                let unsaved = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(before).document.documentBytes)
                XCTAssertNil(unsaved.color)
                XCTAssertEqual(manager.workspace(withID: target.id)?.color, "teal")

                let prepared = expectation(description: "same-swatch retry prepared")
                let gate = WorkspaceDeleteSuspensionGate()
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, remaining in
                    guard id == target.id, remaining == 1 else { return }
                    prepared.fulfill()
                    await gate.wait()
                }
                manager.setWorkspaceColor(target, color: .teal)
                do {
                    try await self.awaitSaveCheckpoint(prepared)
                    let generation = fixture.bridge.projectionObservationStateForTesting.generation
                    _ = try await self.restoreArchivedTabRemotely(in: fixture)
                    let catalog = await fixture.runtime.workspaceStore.snapshot()
                    let adopted = await fixture.observer.waitForProjection(
                        afterGeneration: generation, through: catalog.publicationSequence, requireCatalogApplication: true
                    )
                    _ = try XCTUnwrap(adopted)
                    XCTAssertNil(manager.workspace(withID: target.id)?.color)
                } catch {
                    await gate.open()
                    throw error
                }
                await gate.open()
                try await awaitColorSaveCompletion(manager, workspaceID: target.id)
                let after = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(target.id)
                let saved = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(after).document.documentBytes)
                XCTAssertEqual(saved.color, "teal")
                XCTAssertTrue(saved.composeTabs.contains { $0.id == fixture.restoredTab.id })
            }
        }

        func testCloseWithPendingInactiveMetadataWithoutReinstall() async throws {
            try await assertCloseWithPendingInactiveMetadata(reinstall: false)
        }

        func testCloseWithPendingInactiveMetadataAfterSameBytesReinstall() async throws {
            try await assertCloseWithPendingInactiveMetadata(reinstall: true)
        }

        private func assertCloseWithPendingInactiveMetadata(reinstall: Bool) async throws {
            for rename in [true, false] {
                let tab = ComposeTabState(name: "Active tab")
                let other = WorkspaceModel(name: "Active workspace", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
                try await withProjectionSaveFixture(additionalWorkspaces: [other]) { fixture in
                    let manager = fixture.manager
                    let initial = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                    manager.activeWorkspace = try XCTUnwrap(manager.workspace(withID: other.id))
                    XCTAssertEqual(manager.activeWorkspaceID, other.id)
                    let prepared = self.expectation(description: "inactive metadata save prepared")
                    let gate = WorkspaceDeleteSuspensionGate()
                    let counter = WorkspaceSavePreparationCounter()
                    manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, _ in
                        guard id == initial.id, await counter.increment() == 1 else { return }
                        prepared.fulfill()
                        await gate.wait()
                    }
                    defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
                    if rename {
                        manager.renameWorkspace(initial, newName: "Renamed before close")
                    } else {
                        manager.setWorkspaceHidden(initial, hidden: true)
                    }
                    do {
                        try await self.awaitSaveCheckpoint(prepared)
                        if reinstall {
                            let catalog = await fixture.runtime.workspaceStore.snapshot()
                            let decoded = try catalog.workspaces.map {
                                try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                                    documentBytes: $0.document.documentBytes, fileURL: $0.document.fileURL
                                )
                            }
                            let receipt = manager.applyDomainWorkspaceCatalog(
                                catalog, projection: .full(decoded), preferredActiveWorkspaceID: other.id, rootMapPolicy: .snapshotMetadata
                            ).receipt
                            XCTAssertEqual(try XCTUnwrap(receipt).kind, .full)
                            XCTAssertEqual(manager.workspace(withID: initial.id), initial)
                        }
                        XCTAssertEqual(manager.activeWorkspaceID, other.id)
                    } catch {
                        await gate.open()
                        throw error
                    }
                    manager.prepareForWindowClose()
                    await gate.open()
                    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                    var snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                    while let current = snapshot, ContinuousClock.now < deadline {
                        let model = try JSONDecoder().decode(WorkspaceModel.self, from: current.document.documentBytes)
                        if current.revisions.dirtyRevision == nil,
                           rename ? model.name == "Renamed before close" : model.isHiddenInMenus { break }
                        try await Task.sleep(for: .milliseconds(10))
                        snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                    }
                    let saved = try XCTUnwrap(snapshot)
                    XCTAssertNil(saved.revisions.dirtyRevision)
                    let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
                    XCTAssertEqual(canonical.name, rename ? "Renamed before close" : initial.name)
                    XCTAssertEqual(canonical.isHiddenInMenus, !rename)
                    try await self.assertCanonicalAndDiskRemain(saved, in: fixture)
                }
            }
        }

        func testPreparationDriftRecapturesOnceAndPersistsTheLatestModel() async throws {
            try await assertPreparationDrift(changeCount: 1)
        }

        func testRepeatedPreparationDriftExhaustsWithoutWritingEitherStaleModel() async throws {
            try await assertPreparationDrift(changeCount: 2)
        }

        private func assertPreparationDrift(changeCount: Int) async throws {
            try await withProjectionSaveFixture { fixture in
                let manager = fixture.manager
                let initial = try XCTUnwrap(manager.workspace(withID: fixture.workspace.id))
                let beforeSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                let before = try XCTUnwrap(beforeSnapshot)
                let counter = WorkspaceSavePreparationCounter()
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { id, _, _ in
                    guard id == initial.id else { return }
                    let attempt = await counter.increment()
                    guard attempt <= changeCount else { return }
                    await MainActor.run {
                        guard let index = manager.workspaces.firstIndex(where: { $0.id == id }) else { return }
                        manager.workspaces[index].composeTabs[0].promptText = "Local edit \(attempt)"
                        manager.markWorkspaceDirty(workspaceID: id)
                    }
                }
                defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
                let result: Result<URL, Error>
                do { result = try await .success(manager.saveWorkspaceToFileAsync(initial)) }
                catch { result = .failure(error) }
                let preparationCount = await counter.value
                XCTAssertEqual(preparationCount, 2, "Only one complete recapture is allowed")
                let afterSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
                let after = try XCTUnwrap(afterSnapshot)
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: after.document.documentBytes)
                let diskBytes = try Data(contentsOf: before.document.fileURL)
                let disk = try JSONDecoder().decode(WorkspaceModel.self, from: diskBytes)
                if changeCount == 1 {
                    XCTAssertEqual(try result.get(), before.document.fileURL)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, "Local edit 1")
                    XCTAssertEqual(disk.composeTabs[0].promptText, "Local edit 1")
                    XCTAssertNil(after.revisions.dirtyRevision)
                } else {
                    if case .success = result { XCTFail("Repeated drift must exhaust instead of writing a stale payload") }
                    XCTAssertEqual(after.revisions, before.revisions)
                    XCTAssertEqual(after.document.contentDigest, before.document.contentDigest)
                    XCTAssertEqual(canonical.composeTabs[0].promptText, initial.composeTabs[0].promptText)
                    XCTAssertEqual(disk.composeTabs[0].promptText, initial.composeTabs[0].promptText)
                    XCTAssertEqual(manager.workspace(withID: initial.id)?.composeTabs[0].promptText, "Local edit 2")
                }
                XCTAssertEqual(DomainContentDigest.sha256(diskBytes), after.document.contentDigest)
            }
        }

        private struct ProjectionSaveFixture {
            let runtime: MCPDomainRuntime
            let manager: WorkspaceManagerViewModel
            let bridge: DomainWorkspacePresentationBridge
            let observer: DomainWorkspaceProjectionObserver
            let workspace: WorkspaceModel
            let restoredTab: ComposeTabState
        }

        private enum SaveInterleavingFailure: Error {
            case checkpointTimedOut
        }

        private func withProjectionSaveFixture(
            additionalWorkspaces: [WorkspaceModel] = [],
            configureClient: (@MainActor (inout DomainWorkspaceAuthorityClient) -> Void)? = nil,
            _ body: @MainActor (ProjectionSaveFixture) async throws -> Void
        ) async throws {
            let fallback = ComposeTabState(name: "Current tab")
            let restoredTab = ComposeTabState(name: "Archived session", activeAgentSessionID: UUID())
            var workspace = WorkspaceModel(
                name: "Projection save target", repoPaths: [],
                composeTabs: [fallback], activeComposeTabID: fallback.id
            )
            workspace.stashedTabs = [StashedTab(tab: restoredTab)]
            try writeWorkspace(workspace)
            for additional in additionalWorkspaces {
                try writeWorkspace(additional)
            }
            try writeLegacyIndex([workspace] + additionalWorkspaces)
            let runtime = try await makeRuntime(profileIdentifier: "workspace-projection-save")
            var client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -759)
            configureClient?(&client)
            let manager = makeManager(windowID: -759, domainWorkspaceAuthorityClient: client)
            let bridge = DomainWorkspacePresentationBridge(workspaceManager: manager, client: client)
            let observer = DomainWorkspaceProjectionObserver(bridge: bridge)
            do {
                await manager.awaitInitialized()
                bridge.start()
                let catalog = await runtime.workspaceStore.snapshot()
                let initial = await observer.waitForProjection(
                    afterGeneration: 0, through: catalog.publicationSequence, requireCatalogApplication: true
                )
                _ = try XCTUnwrap(initial)
                try await body(.init(runtime: runtime, manager: manager, bridge: bridge, observer: observer, workspace: workspace, restoredTab: restoredTab))
                await bridge.stopAndJoinForTesting()
                manager.prepareForWindowClose()
                _ = await runtime.shutdown()
            } catch {
                await bridge.stopAndJoinForTesting()
                manager.prepareForWindowClose()
                _ = await runtime.shutdown()
                throw error
            }
        }

        func testActivationLeaseBlocksDeletionClaimUntilSwitchCompletes() async throws {
            let workspace = leakedFixtureWorkspace()
            try writeWorkspace(workspace)
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: workspace.repoPaths[0]),
                withIntermediateDirectories: true
            )
            try writeLegacyIndex([workspace])

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-activation-lease-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let coordinator = WorkspaceActivityCoordinator()
            let activationManager = makeManager(
                windowID: -768,
                workspaceActivityCoordinator: coordinator
            )
            let deletionManager = makeManager(
                windowID: -769,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -769
                ),
                workspaceActivityCoordinator: coordinator
            )
            await activationManager.awaitInitialized()
            await deletionManager.awaitInitialized()

            let activationLeaseAcquired = expectation(description: "activation lease acquired")
            let gate = WorkspaceDeleteSuspensionGate()
            var didSuspend = false
            activationManager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting { workspaceID in
                guard workspaceID == workspace.id, !didSuspend else { return }
                didSuspend = true
                activationLeaseAcquired.fulfill()
                await gate.wait()
            }

            let activationTask = Task {
                await activationManager.switchWorkspace(to: workspace, saveState: false)
            }
            await fulfillment(of: [activationLeaseAcquired], timeout: 2)

            let deletion = await deletionManager.deleteWorkspacesAsync(
                workspaceIDs: [workspace.id],
                leakedTestFixtureWorkspaceIDs: [workspace.id]
            )
            XCTAssertEqual(
                deletion.skippedReasonsByWorkspaceID[workspace.id],
                "Workspace is being activated in another window."
            )
            XCTAssertTrue(deletion.deletedWorkspaceIDs.isEmpty)
            let authoritativeDuringActivation = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(authoritativeDuringActivation.workspaces.contains {
                $0.document.workspaceID == workspace.id
            })

            await gate.open()
            let activation = await activationTask.value
            activationManager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting(nil)
            XCTAssertTrue(activation.didSwitch)
        }

        func testDeletionLeaseRejectsActivationOfLaterBatchWorkspaceWhileFirstDeleteIsSuspended() async throws {
            let firstID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
            let laterID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
            let first = leakedFixtureWorkspace(id: firstID)
            let later = leakedFixtureWorkspace(id: laterID)
            for workspace in [first, later] {
                try writeWorkspace(workspace)
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: workspace.repoPaths[0]),
                    withIntermediateDirectories: true
                )
            }
            try writeLegacyIndex([first, later])

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-delete-lease-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let coordinator = WorkspaceActivityCoordinator()
            let deletionManager = makeManager(
                windowID: -765,
                domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: -765
                ),
                workspaceActivityCoordinator: coordinator
            )
            let activationManager = makeManager(
                windowID: -766,
                workspaceActivityCoordinator: coordinator
            )
            await deletionManager.awaitInitialized()
            await activationManager.awaitInitialized()

            let firstDeleteStarted = expectation(description: "first deletion suspended")
            let gate = WorkspaceDeleteSuspensionGate()
            deletionManager.setWorkspaceDeleteWillExecuteHandlerForTesting { workspaceID in
                guard workspaceID == firstID else { return }
                firstDeleteStarted.fulfill()
                await gate.wait()
            }

            let deletionTask = Task {
                await deletionManager.deleteWorkspacesAsync(
                    workspaceIDs: [firstID, laterID],
                    leakedTestFixtureWorkspaceIDs: [firstID, laterID]
                )
            }
            await fulfillment(of: [firstDeleteStarted], timeout: 2)

            let activation = await activationManager.switchWorkspace(to: later, saveState: false)
            XCTAssertFalse(activation.didSwitch)
            if case let .blocked(message) = activation {
                XCTAssertTrue(message.contains("being deleted"), message)
            } else {
                XCTFail("Expected deletion lease to reject activation, got \(activation)")
            }

            await gate.open()
            let result = await deletionTask.value
            deletionManager.setWorkspaceDeleteWillExecuteHandlerForTesting(nil)

            XCTAssertEqual(Set(result.deletedWorkspaceIDs), [firstID, laterID])
            XCTAssertTrue(result.skippedReasonsByWorkspaceID.isEmpty)
            let authoritativeAfter = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(authoritativeAfter.workspaces.contains { $0.document.workspaceID == laterID })
        }

        func testBulkDeleteRefreshesWorkspaceRevisionAfterSuccessfulDeletion() async throws {
            let firstID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
            let laterID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
            let first = WorkspaceModel(id: firstID, name: "First", repoPaths: ["/tmp/first"])
            let later = WorkspaceModel(id: laterID, name: "Later", repoPaths: ["/tmp/later"])
            for workspace in [first, later] {
                try writeWorkspace(workspace)
            }
            try writeLegacyIndex([first, later])

            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "workspace-delete-refresh-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -770)
            let manager = makeManager(
                windowID: -770,
                domainWorkspaceAuthorityClient: client
            )
            await manager.awaitInitialized()

            let initialLaterSnapshot = await client.canonicalWorkspaceSnapshot(laterID)
            let initialLater = try XCTUnwrap(initialLaterSnapshot)
            var revisedLater = later
            revisedLater.name = "Later Revised"
            var revisionOutcome: DomainCommandOutcome?
            var revisionError: Error?
            manager.setWorkspaceDeleteWillExecuteHandlerForTesting { workspaceID in
                guard workspaceID == firstID else { return }
                do {
                    revisionOutcome = try await client.replaceWorking(
                        revisedLater,
                        fileURL: initialLater.document.fileURL,
                        expectedWorkspaceRevision: initialLater.revisions.workingRevision
                    )
                } catch {
                    revisionError = error
                }
            }

            let result = await manager.deleteWorkspacesAsync(workspaceIDs: [firstID, laterID])
            manager.setWorkspaceDeleteWillExecuteHandlerForTesting(nil)

            XCTAssertNil(revisionError)
            XCTAssertEqual(revisionOutcome?.disposition, .applied)
            XCTAssertEqual(Set(result.deletedWorkspaceIDs), [firstID, laterID])
            XCTAssertTrue(result.failedReasonsByWorkspaceID.isEmpty)
        }

        private func leakedFixtureWorkspace(id: UUID = UUID()) -> WorkspaceModel {
            fixtureStorage.track(WorkspaceModel(
                id: id,
                name: "Agent Mode Chat Switch \(UUID().uuidString.prefix(8))",
                repoPaths: [
                    storageRoot
                        .appendingPathComponent("AgentModeChatSwitchActivationTests-\(UUID().uuidString)", isDirectory: true)
                        .appendingPathComponent("repo", isDirectory: true)
                        .path
                ],
                ephemeralFlag: true
            ))
        }

        private func persistentReadFixtureWorkspace(id: UUID = UUID()) -> WorkspaceModel {
            fixtureStorage.track(WorkspaceModel(
                id: id,
                name: "Persistent Agent Mode MCP Read",
                repoPaths: [
                    storageRoot
                        .appendingPathComponent("PersistentAgentModeMCPReadFileConnectionTests", isDirectory: true)
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                        .path
                ],
                ephemeralFlag: true
            ))
        }

        private func makeRuntime(profileIdentifier: String) async throws -> MCPDomainRuntime {
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "\(profileIdentifier)-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            return runtime
        }

        private func writeWorkspace(_ workspace: WorkspaceModel) throws {
            let fileURL = workspaceFileURL(for: workspace)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(workspace).write(to: fileURL, options: .atomic)
        }

        private func workspaceFileURL(for workspace: WorkspaceModel) -> URL {
            storageRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
        }

        private func writeLegacyIndex(_ workspaces: [WorkspaceModel]) throws {
            let entries = workspaces.map {
                WorkspaceIndexEntry(
                    id: $0.id,
                    name: $0.name,
                    customStoragePath: $0.customStoragePath,
                    isSystemWorkspace: $0.isSystemWorkspace,
                    isHiddenInMenus: $0.isHiddenInMenus
                )
            }
            try JSONEncoder().encode(entries).write(
                to: storageRoot.appendingPathComponent("workspacesIndex.json"),
                options: .atomic
            )
        }

        private func makeManager(
            windowID: Int,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil,
            workspaceActivityCoordinator: WorkspaceActivityCoordinator? = nil,
            performInitialWorkspaceActivation: Bool = false
        ) -> WorkspaceManagerViewModel {
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let aiQueriesService = AIQueriesService(keyManager: keyManager)
            let fileManager = WorkspaceFilesViewModel()
            let apiSettings = APISettingsViewModel(
                aiQueriesService: aiQueriesService,
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: windowID,
                settingsManager: WindowSettingsManager(windowID: windowID)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: domainWorkspaceAuthorityClient,
                workspaceActivityCoordinator: workspaceActivityCoordinator
                    ?? WindowStatesManager.shared.workspaceActivityCoordinator,
                performInitialWorkspaceActivation: performInitialWorkspaceActivation
            )
            managers.append(manager)
            return manager
        }
    }

    @MainActor
    private final class DeletionSessionProvider: WorkspaceSwitchSessionProvider {
        var wasCancelled = false
        func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
            wasCancelled ? [] : [.init(id: "test-agent", count: 1, singularLabel: "agent", pluralLabel: "agents")]
        }

        func cancelSwitchSessions() async {
            wasCancelled = true
        }
    }

    @MainActor
    private final class GatedDeletionSessionProvider: WorkspaceSwitchSessionProvider {
        let cancellationStarted = XCTestExpectation(description: "session cancellation started")
        let cancellationFinished = XCTestExpectation(description: "session cancellation finished")
        private let gate: WorkspaceDeleteSuspensionGate
        private(set) var wasCancelled = false

        init(gate: WorkspaceDeleteSuspensionGate) {
            self.gate = gate
        }

        func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
            wasCancelled
                ? []
                : [.init(id: "gated-agent", count: 1, singularLabel: "agent", pluralLabel: "agents")]
        }

        func cancelSwitchSessions() async {
            cancellationStarted.fulfill()
            await gate.wait()
            wasCancelled = true
            cancellationFinished.fulfill()
        }
    }

    private actor WorkspaceDeleteSuspensionGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private actor WorkspaceOrderedSaveCommands {
        private(set) var pinnedValues: [Bool] = []

        func record(_ pinned: Bool) -> Int {
            pinnedValues.append(pinned)
            return pinnedValues.count
        }
    }

    private actor WorkspaceSavePreparationCounter {
        private(set) var value = 0

        func increment() -> Int {
            value += 1
            return value
        }
    }

    /// The custom-storage preference read seam: the value a test process inherited from a killed run
    /// never pins this run's workspace store, while values the run's own fixtures set and every product
    /// launch are unchanged. Read-only test defaults never publish fixture paths process-wide.
    final class WorkspaceStoragePreferenceTests: XCTestCase {
        private final class StorageDefaults: UserDefaults, @unchecked Sendable {
            private let storedPath: String?

            init(path: String?) {
                storedPath = path
                super.init(suiteName: "workspace-storage-preference-\(UUID().uuidString)")!
            }

            override func string(forKey defaultName: String) -> String? {
                defaultName == WorkspaceStoragePreference.key ? storedPath : super.string(forKey: defaultName)
            }
        }

        private func defaults(storing path: String?) -> UserDefaults {
            // NSArgumentDomain is shared even by named suites. Publishing synthetic storage paths
            // there can redirect unrelated live workspace tasks while this fixture is alive.
            StorageDefaults(path: path)
        }

        func testFixtureDefaultsDoNotChangeArgumentDomain() {
            let original = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary
            for path in [stale, nil] {
                withExtendedLifetime(defaults(storing: path)) {
                    XCTAssertEqual(
                        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary,
                        original,
                        "Fixture defaults must not replace or clear the process-wide argument domain"
                    )
                }
            }
        }

        private let stale = "/var/folders/x/T/rpce-local-tests-gone/25bf8e1a2393f110/new-window-selection-1/Workspaces"

        func testProductLaunchUsesTheStoredValue() {
            XCTAssertEqual(WorkspaceStoragePreference.customStoragePath(defaults: defaults(storing: stale), environment: [:]), stale)
            XCTAssertNil(WorkspaceStoragePreference.customStoragePath(defaults: defaults(storing: nil), environment: [:]))
        }

        func testTestRunIgnoresOnlyTheInheritedValueAndHonorsItsOwnFixtures() {
            let environment = [
                WorkspaceStoragePreference.testSandboxEnvironmentKey: "/var/folders/x/T/rpce-local-tests-now/25bf8e1a2393f110",
                WorkspaceStoragePreference.inheritedPreferenceEnvironmentKey: stale
            ]
            XCTAssertNil(
                WorkspaceStoragePreference.customStoragePath(defaults: defaults(storing: stale), environment: environment),
                "the store a killed run left pinned is never adopted"
            )
            // A fixture's own storage, even outside the sandbox (FileManager's per-user temporary
            // directory), is honored, and so is a later restore of a different value.
            let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString)").path
            XCTAssertEqual(WorkspaceStoragePreference.customStoragePath(defaults: defaults(storing: fixture), environment: environment), fixture)
            // Inherited but inside this run's own sandbox: honored.
            let inside = "/var/folders/x/T/rpce-local-tests-now/25bf8e1a2393f110/Workspaces"
            XCTAssertEqual(
                WorkspaceStoragePreference.customStoragePath(
                    defaults: defaults(storing: inside),
                    environment: environment.merging([WorkspaceStoragePreference.inheritedPreferenceEnvironmentKey: inside]) { $1 }
                ),
                inside
            )
        }
    }
#endif
