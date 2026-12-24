import Combine
import Foundation
import Observation
import os
@testable import RepoPromptApp
import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    @MainActor
    final class WorkspaceReadSelectionMirrorTests: XCTestCase {
        func testCommittedEventsInvalidatePromptAndWorkspaceBeforeTheNextRead() async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                let manager = try XCTUnwrap(fixture.manager)
                let prompt = manager.promptViewModel
                let workspaceID = fixture.workspace.id
                let version = manager.stateVersionByWorkspaceID[workspaceID, default: 0]
                fixture.files.selectionClearedPublisher.send()
                XCTAssertGreaterThan(manager.stateVersionByWorkspaceID[workspaceID, default: 0], version)

                _ = prompt.promptSnapshotEntriesForChatCached()
                XCTAssertNotNil(prompt.chatPromptEntriesCache)
                prompt.tokenCountingViewModel.tokenCalculationCompletedPublisher.send()
                XCTAssertNil(prompt.chatPromptEntriesCache)

                let deltaVersion = prompt.chatFileSystemDeltaVersion
                fixture.files.fileSystemDeltasAppliedPublisher.send(.init(rootKey: fixture.rootPaths[0], deltas: []))
                XCTAssertEqual(prompt.chatFileSystemDeltaVersion, deltaVersion &+ 1)
            }
        }

        func testDrawerReceivesCurrentTabChangesInsideTheSelectionMirror() async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                let manager = try XCTUnwrap(fixture.manager)
                let original = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
                let created = await manager.promptViewModel.createBackgroundComposeTab(strategy: .blank, name: "Other")
                let other = try XCTUnwrap(created)
                try await fixture.settle()
                let coordinator = WorkspaceSelectionCoordinator(
                    workspaceManager: manager,
                    store: fixture.files.workspaceFileContextStore,
                    onChange: fixture.files.selectionChanges.receive
                )
                manager.attachSelectionCoordinator(coordinator)

                var delivered: [UUID] = []
                for (index, tabID) in [original, other.id].enumerated() {
                    let position = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    manager.workspaces[position].activeComposeTabID = tabID
                    let drawer = AgentContextExportViewContext(
                        promptManager: manager.promptViewModel,
                        selectionCoordinator: coordinator,
                        currentTabID: tabID,
                        activeAgentSessionID: nil,
                        worktreeBindingsProvider: nil
                    )
                    let subscription = drawer.selectionChangesPublisher.sink { change in
                        guard change.source == .runtimeMutation else { return }
                        XCTAssertTrue(drawer.tabMatchesSelectionChange(change))
                        XCTAssertTrue(coordinator.isApplyingSelectionMirror)
                        delivered.append(tabID)
                    }
                    let path = fixture.rootPaths[index] + "/README.md"
                    await coordinator.persistActiveSelection(StoredSelection(selectedPaths: [path]))
                    XCTAssertEqual(delivered.last, tabID)
                    await fixture.files.waitForPendingPresentationTasks()
                    XCTAssertEqual(fixture.files.selectedFiles.map(\.fullPath), [path])
                    subscription.cancel()
                }
                XCTAssertEqual(delivered, [original, other.id])
            }
        }

        func testSelectionMirrorAllowsSavingThePresentedPromptWithTheCanonicalSelection() async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                let manager = try XCTUnwrap(fixture.manager)
                let active = try XCTUnwrap(manager.activeWorkspace)
                let tabID = try XCTUnwrap(active.activeComposeTabID)
                manager.promptViewModel.loadComposeTabsFromWorkspace(active, syncPromptText: true)
                XCTAssertEqual(manager.promptViewModel.activeComposeTabID, tabID)
                let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: tabID)
                let selection = StoredSelection(selectedPaths: [fixture.rootPaths[0] + "/README.md"])
                var tab = try XCTUnwrap(manager.composeTab(for: identity))
                tab.selection = selection
                XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID))
                let coordinator = WorkspaceSelectionCoordinator(workspaceManager: manager, store: fixture.files.workspaceFileContextStore)
                manager.attachSelectionCoordinator(coordinator)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == identity.workspaceID })
                let text = "Edit while files are loading"
                var observedMirror = false
                var capture: ComposeTabState?
                // Observe the first physical change synchronously, before the file UI settles.
                let observation = fixture.files.events.codemapAutoEnabledChanges.dropFirst().sink { _ in
                    guard coordinator.isApplyingSelectionMirror, !observedMirror else { return }
                    observedMirror = true
                    manager.promptViewModel.promptText = text
                    capture = manager.captureActiveTabSnapshotForWorkspaceIndex(index, publishWorkingCapture: false)
                }
                defer { observation.cancel() }
                let outcome = await manager.applyStoredSelectionMirror(for: identity)
                XCTAssertEqual(outcome, .converged)
                XCTAssertTrue(observedMirror)
                let saved = try XCTUnwrap(capture)
                XCTAssertEqual(saved.promptText, text)
                XCTAssertEqual(saved.selection, selection)
                XCTAssertEqual(manager.composeTab(for: identity)?.promptText, text)
            }
        }

        func testFocusChangeDuringMirrorPreservesIdentityAndCancellation() async throws {
            enum Transition: CaseIterable {
                case background, backgroundSelectionChanged, activeSelectionABA, removed, cancelled

                var expected: WorkspaceSelectionCoordinator.SelectionMirrorOutcome {
                    switch self {
                    case .background, .backgroundSelectionChanged, .activeSelectionABA: .converged
                    case .removed: .invalidated
                    case .cancelled: .cancelled
                    }
                }
            }

            for transition in Transition.allCases {
                try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                    let manager = try XCTUnwrap(fixture.manager)
                    let original = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
                    let created = await manager.promptViewModel.createBackgroundComposeTab(strategy: .blank, name: "Other")
                    let other = try XCTUnwrap(created)
                    await manager.debugDrainScheduledSaves()
                    try await fixture.settle()
                    let identity = WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: original)
                    let selection = StoredSelection(selectedPaths: [fixture.rootPaths[0] + "/README.md"])
                    var tab = try XCTUnwrap(manager.composeTab(for: identity))
                    tab.selection = selection
                    XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID))
                    let coordinator = WorkspaceSelectionCoordinator(workspaceManager: manager, store: fixture.files.workspaceFileContextStore)
                    manager.attachSelectionCoordinator(coordinator)
                    let before = fixture.files.snapshotSelection()
                    let gate = fixture.makeGate()
                    let entered = XCTestExpectation(description: "physical mirror entered")
                    manager.selectionMirrorWillApply = {
                        manager.selectionMirrorWillApply = nil
                        entered.fulfill()
                        await gate.wait()
                    }
                    defer { manager.selectionMirrorWillApply = nil }
                    let mirror = Task { await manager.applyStoredSelectionMirror(for: identity) }
                    do {
                        try await fixture.awaitGateEvent(entered)
                        let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == identity.workspaceID })
                        var expectedSelection = selection
                        if transition != .activeSelectionABA {
                            manager.workspaces[index].activeComposeTabID = other.id
                        }
                        switch transition {
                        case .background: break
                        case .backgroundSelectionChanged, .activeSelectionABA:
                            tab.selection = StoredSelection(selectedPaths: [fixture.rootPaths[1] + "/README.md"])
                            XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID))
                            if transition == .activeSelectionABA {
                                tab.selection = selection
                                XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: identity.workspaceID))
                            }
                            expectedSelection = tab.selection
                        case .removed:
                            manager.workspaces[index].composeTabs.removeAll { $0.id == original }
                        case .cancelled:
                            mirror.cancel()
                        }
                        gate.release()
                        let result = await mirror.value
                        try await fixture.perform("physical mirror cleanup") {
                            while coordinator.selectionMirrorDebugSnapshot().activePhysicalWorkerCount != 0 {
                                try Task.checkCancellation()
                                await Task.yield()
                            }
                        }
                        XCTAssertEqual(result, transition.expected, "\(transition)")
                        if transition == .activeSelectionABA {
                            XCTAssertEqual(Set(fixture.files.selectedFiles.map(\.fullPath)), Set(selection.selectedPaths))
                        } else {
                            XCTAssertEqual(fixture.files.snapshotSelection(), before, "\(transition)")
                        }
                        if transition != .removed {
                            XCTAssertEqual(manager.composeTab(for: identity)?.selection, expectedSelection, "\(transition)")
                        }
                    } catch {
                        mirror.cancel()
                        gate.release()
                        _ = await mirror.value
                        throw error
                    }
                    withExtendedLifetime(coordinator) {}
                }
            }
        }

        func testCodemapEventCommitsModeAndClearedManualFilesBeforeTheNextRead() async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                let manager = try XCTUnwrap(fixture.manager)
                let files = try XCTUnwrap(fixture.files)
                let active = try XCTUnwrap(manager.activeWorkspace)
                manager.promptViewModel.loadComposeTabsFromWorkspace(active, syncPromptText: true)
                let coordinator = WorkspaceSelectionCoordinator(workspaceManager: manager, store: files.workspaceFileContextStore)
                manager.attachSelectionCoordinator(coordinator)
                let identity = try XCTUnwrap(coordinator.activeSelectionIdentity())
                let tab = try XCTUnwrap(manager.composeTab(for: identity))
                let path = fixture.rootPaths[0] + "/README.md"
                let matches = await files.findFiles(atPaths: [path], profile: .mcpSelection)
                let file = try XCTUnwrap(matches[path])
                XCTAssertTrue(files.codemapAutoEnabled)
                XCTAssertTrue(tab.selection.codemapAutoEnabled)
                coordinator.protectCanonicalMCPSelectionFromDeferredUISnapshots(tab.selection, for: identity)

                let initial = files.selectionStateRevision
                var publishedRevision: UInt64?
                let subscription = files.events.codemapAutoEnabledChanges.dropFirst().sink { _ in
                    publishedRevision = files.selectionStateRevision
                }
                defer { subscription.cancel() }
                files.enterManualCodemapMode()
                XCTAssertGreaterThan(files.selectionStateRevision, initial)
                XCTAssertEqual(publishedRevision, files.selectionStateRevision)
                XCTAssertEqual(manager.composeTab(for: identity)?.selection.codemapAutoEnabled, false)

                files.resetManualCodemapFiles([file])
                XCTAssertEqual(files.snapshotSelection().manualCodemapPaths, [path])
                files.codemapAutoEnabled = true
                XCTAssertEqual(publishedRevision, files.selectionStateRevision)
                XCTAssertEqual(coordinator.activeSelectionSnapshot(flushPendingUI: false).selection, StoredSelection())
            }
        }

        func testDelayedSidebarReadPreservesUnresolvedRuntimeSelectionUntilUserEdit() async throws {
            try await checkDelayedSidebarRead(usingFirstTabFallback: false)
            try await checkDelayedSidebarRead(usingFirstTabFallback: true)
        }

        private func checkDelayedSidebarRead(usingFirstTabFallback: Bool) async throws {
            try await WorkspaceAuthorityRootTestFixture.withFixture { fixture in
                let manager = try XCTUnwrap(fixture.manager)
                let files = try XCTUnwrap(fixture.files)
                if usingFirstTabFallback {
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    manager.workspaces[index].activeComposeTabID = nil
                    XCTAssertNil(manager.activeWorkspace?.activeComposeTabID)
                }
                let active = try XCTUnwrap(manager.activeWorkspace)
                manager.promptViewModel.loadComposeTabsFromWorkspace(active, syncPromptText: true)
                let coordinator = WorkspaceSelectionCoordinator(
                    workspaceManager: manager,
                    store: files.workspaceFileContextStore,
                    onChange: files.selectionChanges.receive
                )
                manager.attachSelectionCoordinator(coordinator)
                let identity = try XCTUnwrap(coordinator.activeSelectionIdentity())
                XCTAssertEqual(manager.promptViewModel.activeComposeTabID, identity.tabID)
                let selection = StoredSelection(
                    manualCodemapPaths: [fixture.rootPaths[0] + "/missing-\(UUID()).swift"],
                    codemapAutoEnabled: false
                )
                let initial = files.selectionStateRevision
                await coordinator.persistSelection(selection, for: identity, source: .runtimeMutation)
                await files.waitForPendingPresentationTasks()
                XCTAssertGreaterThan(files.selectionStateRevision, initial)
                XCTAssertFalse(files.codemapAutoEnabled)
                XCTAssertTrue(files.snapshotSelection().manualCodemapPaths.isEmpty)
                XCTAssertEqual(manager.composeTab(for: identity)?.selection, selection)

                let read = coordinator.selectionSnapshot(for: identity.tabID, flushPendingUIIfActive: true)
                XCTAssertEqual(read?.selection, selection)
                XCTAssertEqual(manager.composeTab(for: identity)?.selection, selection)
                files.codemapAutoEnabled = true
                let edited = coordinator.selectionSnapshot(for: identity.tabID, flushPendingUIIfActive: true)
                XCTAssertEqual(edited?.selection, files.snapshotSelection())
                XCTAssertNotEqual(edited?.selection, selection)
            }
        }

        func testWorkspaceFilesObservationTracksPropertiesIndependentlyAndBridgesCombine() throws {
            _ = try WorkspaceTestProcessSandbox.validate()
            let defaults = UserDefaults.standard
            let previousSortMethod = defaults.object(forKey: "fileTreeSortMethod")
            defaults.set(SortMethod.nameAscending.rawValue, forKey: "fileTreeSortMethod")
            defer {
                if let previousSortMethod {
                    defaults.set(previousSortMethod, forKey: "fileTreeSortMethod")
                } else {
                    defaults.removeObject(forKey: "fileTreeSortMethod")
                }
            }

            let files = WorkspaceFilesViewModel()
            var loadingEvents: [Bool] = []
            var codemapAutoEvents: [Bool] = []
            var rootFolderCounts: [Int] = []
            var cancellables = Set<AnyCancellable>()
            files.events.isLoadingChanges.sink { loadingEvents.append($0) }.store(in: &cancellables)
            files.events.codemapAutoEnabledChanges.sink { codemapAutoEvents.append($0) }.store(in: &cancellables)
            files.events.rootFoldersChanges.sink { rootFolderCounts.append($0.count) }.store(in: &cancellables)

            XCTAssertEqual(loadingEvents, [false])
            XCTAssertEqual(codemapAutoEvents, [true])
            XCTAssertEqual(rootFolderCounts, [0])

            let selectionRevisionHits = OSAllocatedUnfairLock(initialState: 0)
            let isLoadingHits = OSAllocatedUnfairLock(initialState: 0)
            let sortMethodHits = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = files.selectionStateRevision
            } onChange: {
                selectionRevisionHits.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = files.isLoading
            } onChange: {
                isLoadingHits.withLock { $0 += 1 }
            }
            withObservationTracking {
                _ = files.currentSortMethod
            } onChange: {
                sortMethodHits.withLock { $0 += 1 }
            }

            files.setIsLoading(true)
            XCTAssertEqual(isLoadingHits.withLock { $0 }, 1)
            XCTAssertEqual(selectionRevisionHits.withLock { $0 }, 0)
            XCTAssertEqual(sortMethodHits.withLock { $0 }, 0)
            XCTAssertEqual(loadingEvents, [false, true])

            files.setFileTreeSortMethod(.nameDescending)
            XCTAssertEqual(sortMethodHits.withLock { $0 }, 1)
            XCTAssertEqual(selectionRevisionHits.withLock { $0 }, 0)
            XCTAssertEqual(defaults.string(forKey: "fileTreeSortMethod"), SortMethod.nameDescending.rawValue)

            files.codemapAutoEnabled = false
            XCTAssertEqual(selectionRevisionHits.withLock { $0 }, 1)
            XCTAssertEqual(codemapAutoEvents, [true, false])

            let folder = FolderViewModel(
                folder: Folder(name: "Root", path: "/tmp/obs-root", modificationDate: Date()),
                rootPath: "/tmp/obs-root"
            )
            files.appendRootFolder(folder)
            XCTAssertEqual(rootFolderCounts, [0, 1])
        }
    }
#endif
