import MCP
@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import RepoPromptMCPToolOutput
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    /// Regression coverage for #829: a workspace created through the domain authority after the
    /// legacy `workspacesIndex.json` froze must remain resolvable after an app restart.
    @MainActor
    final class WorkspaceRegistryRestartResolutionTests: XCTestCase {
        private var originalMCPAutoStart = false
        private var originalStoragePath: String?
        private var storageRoot: URL!
        private var repoRoot: URL!
        private var managers: [WorkspaceManagerViewModel] = []

        override func setUp() async throws {
            try await super.setUp()
            originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            originalStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            let temporaryRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            storageRoot = temporaryRoot
                .appendingPathComponent("WorkspaceRegistryRestartResolutionTests-\(UUID().uuidString)", isDirectory: true)
            repoRoot = temporaryRoot
                .appendingPathComponent("WorkspaceRegistryRestartResolutionRepos-\(UUID().uuidString)", isDirectory: true)
            storageRoot = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: storageRoot)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: repoRoot, withIntermediateDirectories: true)
            UserDefaults.standard.set(storageRoot.path, forKey: "GlobalCustomStorageURL")
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
        }

        override func tearDown() async throws {
            managers.forEach { $0.prepareForWindowClose() }
            managers.removeAll()
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
            try? FileManager.default.removeItem(at: storageRoot)
            try? FileManager.default.removeItem(at: repoRoot)
            if let originalStoragePath {
                UserDefaults.standard.set(originalStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
            try await super.tearDown()
        }

        func testCatalogOnlyWorkspaceCreatedAfterLegacyIndexFreezeResolvesAfterRestart() async throws {
            // Pre-existing store: N workspaces registered only in the legacy index.
            let legacyWorkspaces = try (0 ..< 8).map { index in
                let root = try makeRepoDirectory("legacy-\(index)")
                return WorkspaceModel(
                    id: UUID(),
                    dateModified: Date(timeIntervalSince1970: TimeInterval(100 + index)),
                    name: "Legacy \(index)",
                    repoPaths: [root],
                    lastUsed: Date(timeIntervalSince1970: TimeInterval(100 + index))
                )
            }
            for workspace in legacyWorkspaces {
                try writeWorkspace(workspace)
            }
            try writeLegacyIndex(legacyWorkspaces)
            let legacyIDs = Set(legacyWorkspaces.map(\.id))

            let configuration = DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-registry-restart-\(UUID().uuidString)",
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            )

            // First app run: the authority owns the registry, so a workspace created in-session
            // lands in the runtime catalog while the legacy index stays frozen.
            let extraRoot = try makeRepoDirectory("created-after-freeze")
            let firstRuntime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await firstRuntime.start()
            let firstClient = DomainWorkspaceAuthorityClient(store: firstRuntime.workspaceStore, windowID: -829)
            let firstManager = makeManager(windowID: -829, domainWorkspaceAuthorityClient: firstClient)
            await firstManager.awaitInitialized()
            let creation = try firstManager.createPersistentWorkspace(
                name: "Created After Freeze",
                repoPaths: [extraRoot]
            )
            let createOutcome = try await creation.join()
            XCTAssertTrue(
                createOutcome.disposition == .applied || createOutcome.disposition == .deduplicated,
                "Creation must commit through the authority."
            )
            let extraID = creation.workspaceID
            XCTAssertFalse(legacyIDs.contains(extraID))

            let firstSnapshot = await firstRuntime.workspaceStore.snapshot()
            XCTAssertTrue(firstSnapshot.workspaces.contains { $0.document.workspaceID == extraID })
            XCTAssertEqual(
                try Set(legacyIndexEntries().map(\.id)),
                legacyIDs,
                "Precondition: authority-owned managers never rewrite the legacy index."
            )
            XCTAssertTrue(
                try catalogFileContents().contains(extraID.uuidString),
                "Precondition: the durable runtime catalog records the post-freeze workspace."
            )

            firstManager.prepareForWindowClose()
            _ = await firstRuntime.shutdown()

            // Fresh launch against the same store.
            let restartedRuntime = MCPDomainRuntime(configuration: configuration, runtimeID: UUID())
            try await restartedRuntime.start()
            defer { Task { _ = await restartedRuntime.shutdown() } }
            let restartedClient = DomainWorkspaceAuthorityClient(
                store: restartedRuntime.workspaceStore,
                windowID: -830
            )
            let restartedManager = makeManager(windowID: -830, domainWorkspaceAuthorityClient: restartedClient)
            XCTAssertTrue(restartedManager.workspaces.isEmpty, "Authority-backed construction must not load the legacy corpus.")
            XCTAssertEqual(try Set(legacyIndexEntries().map(\.id)), legacyIDs)
            await restartedManager.awaitInitialized()

            let restartedSnapshot = await restartedRuntime.workspaceStore.snapshot()
            XCTAssertTrue(restartedSnapshot.isBootstrapped)
            XCTAssertEqual(
                Set(restartedSnapshot.workspaces.map(\.document.workspaceID)),
                legacyIDs.union([extraID])
            )

            // manage_workspaces list / switch inventory (WindowRoutingService.loadWorkspaceDiskSnapshot).
            let inventory = await restartedManager.loadWorkspaceSnapshotFromDisk()
            XCTAssertEqual(Set(inventory.map(\.id)), legacyIDs.union([extraID]))
            let listed = WindowRoutingService.workspaceInventoryModels(
                inventory,
                authorityIncompleteWorkspaceIDs: restartedManager.pendingConsolidatedRestoreIDs,
                includeHidden: false
            )
            XCTAssertTrue(listed.contains { $0.id == extraID && $0.name == "Created After Freeze" })

            // bind_context working_dirs exact-path matching over the same inventory.
            let exactMatches = WindowRoutingService.test_collapsedWorkingDirsWorkspaceMatches(
                workingDirs: [extraRoot],
                diskWorkspaces: listed,
                activeWindows: []
            )
            XCTAssertEqual(exactMatches.map(\.workspace.id), [extraID])

            // Authority exact-root folder-open resolution.
            let folderSelection = try await restartedManager.persistentFolderOpenSelection(forFolderPath: extraRoot)
            guard case let .matched(matchedWorkspace) = folderSelection else {
                return XCTFail("Expected an exact-root match for the post-freeze workspace, got \(folderSelection)")
            }
            XCTAssertEqual(matchedWorkspace.id, extraID)

            // Routing catalog used by deep links / window routing.
            let routingSnapshot = await restartedManager.workspaceRoutingCatalogSnapshot()
            let routingCatalog = try XCTUnwrap(routingSnapshot)
            XCTAssertTrue(routingCatalog.contains { $0.id == extraID })

            // The in-window presentation list adopts the authority projection.
            let bridge = DomainWorkspacePresentationBridge(
                workspaceManager: restartedManager,
                client: restartedClient
            )
            bridge.start()
            let projected = await bridge.waitUntilProjected(through: restartedSnapshot.publicationSequence)
            XCTAssertTrue(projected)
            XCTAssertEqual(Set(restartedManager.workspaces.map(\.id)), legacyIDs.union([extraID]))
            XCTAssertEqual(restartedManager.workspace(withID: extraID)?.repoPaths, [extraRoot])
            await bridge.stopAndJoinForTesting()
        }

        // MARK: - Helpers

        private func makeRepoDirectory(_ name: String) throws -> String {
            let url = repoRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        }

        private func writeWorkspace(_ workspace: WorkspaceModel) throws {
            let fileURL = storageRoot
                .appendingPathComponent(
                    DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id),
                    isDirectory: true
                )
                .appendingPathComponent("workspace.json")
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(workspace).write(to: fileURL, options: .atomic)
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

        private func legacyIndexEntries() throws -> [WorkspaceIndexEntry] {
            try JSONDecoder().decode(
                [WorkspaceIndexEntry].self,
                from: Data(contentsOf: storageRoot.appendingPathComponent("workspacesIndex.json"))
            )
        }

        private func catalogFileContents() throws -> String {
            let runtimeVersionRoot = storageRoot
                .appendingPathComponent("runtime-state", isDirectory: true)
                .appendingPathComponent("DomainRuntime", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
            let profileDirectories = try FileManager.default.contentsOfDirectory(
                at: runtimeVersionRoot,
                includingPropertiesForKeys: nil
            )
            let catalogURL = try XCTUnwrap(
                profileDirectories
                    .map { $0.appendingPathComponent("workspace-catalog.json") }
                    .first { FileManager.default.fileExists(atPath: $0.path) }
            )
            return try String(contentsOf: catalogURL, encoding: .utf8)
        }

        private func makeManager(
            windowID: Int,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient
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
                workspaceActivityCoordinator: WorkspaceActivityCoordinator(),
                performInitialWorkspaceActivation: false
            )
            managers.append(manager)
            return manager
        }
    }
#endif

@MainActor
final class WorkspaceCatalogStoreTests: XCTestCase {
    func testCatalogStoreServesChooserAndMenuQueriesFromLightweightMetadata() async throws {
        let fixture = try CatalogStoreRuntimeFixture()
        defer { fixture.remove() }

        let savedWS = WorkspaceModel(
            name: "Alpha Project",
            repoPaths: ["/Users/dev/alpha"],
            color: WorkspaceColor.teal.rawValue,
            lastUsed: Date(timeIntervalSinceReferenceDate: 500),
            isSavedWorkspace: true
        )
        let tempWS = WorkspaceModel(
            name: "Scratch Worktree",
            repoPaths: ["/tmp/scratch-worktree"],
            color: WorkspaceColor.yellow.rawValue,
            lastUsed: Date(timeIntervalSinceReferenceDate: 600),
            isSavedWorkspace: false
        )
        let hiddenWS = WorkspaceModel(
            name: "Hidden Project",
            repoPaths: ["/Users/dev/hidden"],
            lastUsed: Date(timeIntervalSinceReferenceDate: 700),
            isHiddenInMenus: true,
            isSavedWorkspace: true
        )
        let systemWS = WorkspaceModel(
            name: "System",
            repoPaths: [],
            lastUsed: Date(timeIntervalSinceReferenceDate: 800),
            isSystemWorkspace: true
        )

        for model in [savedWS, tempWS, hiddenWS, systemWS] {
            let outcome = try await fixture.create(model)
            XCTAssertEqual(outcome.disposition, .applied)
        }

        // Open a fresh cold runtime so WorkspaceCatalogStore populates via fastCatalogSummarySnapshot
        let coldRuntime = fixture.makeRuntime()
        let catalogStore = WorkspaceCatalogStore(store: coldRuntime.workspaceStore)
        defer { catalogStore.stop() }
        await catalogStore.awaitLoaded()

        XCTAssertTrue(catalogStore.isLoaded)
        XCTAssertEqual(catalogStore.entries.count, 4)
        XCTAssertEqual(catalogStore.entry(id: savedWS.id)?.workspaceColor, .teal)
        XCTAssertEqual(catalogStore.entry(id: tempWS.id)?.workspaceColor, .yellow)
        XCTAssertTrue(catalogStore.entry(id: tempWS.id)?.isTemporaryWorkspace == true)
        XCTAssertTrue(catalogStore.entry(id: savedWS.id)?.isTemporaryWorkspace == false)

        // Default menu query excludes system, hidden, and temporary workspaces
        let defaultMenu = catalogStore.menuEntries()
        XCTAssertEqual(defaultMenu.map(\.id), [savedWS.id])

        // Compact chooser returns saved recent workspaces
        let compact = catalogStore.chooserEntries(for: .compact(maxRecent: 5))
        XCTAssertEqual(compact.map(\.id), [savedWS.id])

        // Expanded chooser filters by collection and search text across name and repoPaths
        let savedFiltered = catalogStore.chooserEntries(for: .expanded(collection: .saved, searchText: "alpha"))
        XCTAssertEqual(savedFiltered.map(\.id), [savedWS.id])
        let tempFiltered = catalogStore.chooserEntries(for: .expanded(collection: .temporary, searchText: "worktree"))
        XCTAssertEqual(tempFiltered.map(\.id), [tempWS.id])
    }

    func testCatalogStoreAtomicMutationsAndLiveEventsPreserveTabs() async throws {
        let fixture = try CatalogStoreRuntimeFixture()
        defer { fixture.remove() }

        let runtime = fixture.makeRuntime()
        let catalogStore = WorkspaceCatalogStore(store: runtime.workspaceStore)
        defer { catalogStore.stop() }
        await catalogStore.awaitLoaded()

        let tab = ComposeTabState(name: "Active Tab", promptText: "Important user prompt")
        let initial = WorkspaceModel(
            name: "Before Rename",
            repoPaths: ["/Users/dev/repo"],
            isSavedWorkspace: false,
            composeTabs: [tab],
            activeComposeTabID: tab.id
        )
        let created = try await fixture.create(initial, in: runtime)
        XCTAssertEqual(created.disposition, .applied)

        // Wait for live event to populate the store
        try await waitUntil { catalogStore.entry(id: initial.id)?.name == "Before Rename" }

        // Rename, set color, promote to saved library, touch lastUsed, hide
        let renamed = await catalogStore.rename(workspaceID: initial.id, newName: "After Rename")
        XCTAssertEqual(renamed.disposition, .applied)
        XCTAssertEqual(catalogStore.entry(id: initial.id)?.name, "After Rename")

        let colored = await catalogStore.setColor(workspaceID: initial.id, color: .violet)
        XCTAssertEqual(colored.disposition, .applied)
        XCTAssertEqual(catalogStore.entry(id: initial.id)?.workspaceColor, .violet)

        let promoted = await catalogStore.setLibraryMembership(workspaceID: initial.id, saved: true)
        XCTAssertEqual(promoted.disposition, .applied)
        XCTAssertEqual(catalogStore.entry(id: initial.id)?.isSavedWorkspace, true)

        let hidden = await catalogStore.setHiddenInMenus(workspaceID: initial.id, hidden: true)
        XCTAssertEqual(hidden.disposition, .applied)
        XCTAssertEqual(catalogStore.entry(id: initial.id)?.isHiddenInMenus, true)

        // Verify compose tab & prompt survived intact in canonical document
        let canonicalSnapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(initial.id)
        let canonical = try XCTUnwrap(canonicalSnapshot)
        let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
        XCTAssertEqual(decoded.name, "After Rename")
        XCTAssertEqual(decoded.color, WorkspaceColor.violet.rawValue)
        XCTAssertEqual(decoded.isSavedWorkspace, true)
        XCTAssertTrue(decoded.isHiddenInMenus)
        XCTAssertEqual(decoded.composeTabs.count, 1)
        XCTAssertEqual(decoded.composeTabs.first?.promptText, "Important user prompt")

        // Delete workspace through authority and verify live removal from catalog store
        let deleted = await runtime.workspaceStore.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .deleteWorkspace(workspaceID: initial.id)
        ))
        XCTAssertEqual(deleted.disposition, .applied)
        try await waitUntil { catalogStore.entry(id: initial.id) == nil }
    }

    func testAppDomainRuntimeCompositionSharesSingleCatalogStorePerRuntime() throws {
        let fixture = try CatalogStoreRuntimeFixture()
        defer { fixture.remove() }
        let runtime = fixture.makeRuntime()

        let first = AppDomainRuntimeComposition.shared.workspaceCatalogStore(for: runtime)
        let second = AppDomainRuntimeComposition.shared.workspaceCatalogStore(for: runtime)
        XCTAssertTrue(first === second, "All windows for a runtime must share one process-owned WorkspaceCatalogStore")
        first.stop()
    }

    func testAppDomainRuntimeCompositionSharesSingleWorkspaceRuntimeRegistryPerRuntime() async throws {
        let fixture = try CatalogStoreRuntimeFixture()
        defer { fixture.remove() }
        let runtime = fixture.makeRuntime()

        let first = AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: runtime)
        let second = AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: runtime)
        XCTAssertTrue(first === second, "All windows for a runtime must share one process-owned WorkspaceRuntimeRegistry")
        await first.shutdown()
    }

    func testCreateDistinctWorkspacesForSharedFolderAndMonorepoSubfolders() async throws {
        let fixture = try CatalogStoreRuntimeFixture()
        defer { fixture.remove() }

        let sharedFolder = fixture.root.appendingPathComponent("monorepo/pkg-a", isDirectory: true)
        let secondFolder = fixture.root.appendingPathComponent("monorepo/pkg-b", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)

        let runtime = fixture.makeRuntime()
        try await runtime.start()
        defer { Task { _ = await runtime.shutdown() } }

        let catalogStore = WorkspaceCatalogStore(store: runtime.workspaceStore)
        defer { catalogStore.stop() }
        await catalogStore.awaitLoaded()

        let client = DomainWorkspaceAuthorityClient(
            store: runtime.workspaceStore,
            windowID: -950,
            metadataPathPolicy: runtime.configuration.metadataPathPolicy
        )
        let fileURLForWorkspace: (WorkspaceModel) -> URL = { model in
            fixture.workspacesRoot
                .appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: model.name, id: model.id), isDirectory: true)
                .appendingPathComponent("workspace.json")
        }

        // 1) openMatchingOrCreateFolderWorkspace creates on first open and reuses on second open.
        let first = try await client.openMatchingOrCreateFolderWorkspace(
            folderURL: sharedFolder,
            fileURL: fileURLForWorkspace
        )
        XCTAssertEqual(first.provenance, .created)
        XCTAssertEqual(first.workspace.lifecycleKind, .saved)

        let reopened = try await client.openMatchingOrCreateFolderWorkspace(
            folderURL: sharedFolder,
            fileURL: fileURLForWorkspace
        )
        XCTAssertEqual(reopened.provenance, .reused)
        XCTAssertEqual(reopened.workspace.id, first.workspace.id)

        // 2) createDistinctWorkspaceForFolders creates a brand-new distinct workspace over the same folder.
        let distinct = try await client.createDistinctWorkspaceForFolders(
            folderURLs: [sharedFolder],
            name: "Second View",
            fileURL: fileURLForWorkspace
        )
        XCTAssertEqual(distinct.provenance, .created)
        XCTAssertNotEqual(distinct.workspace.id, first.workspace.id)
        XCTAssertEqual(distinct.workspace.repoPaths, [sharedFolder.standardizedFileURL.path])
        XCTAssertEqual(distinct.workspace.lifecycleKind, .saved)

        // 3) Multi-folder monorepo workspace with overlapping roots coexists cleanly.
        let monorepo = try await client.createDistinctWorkspaceForFolders(
            folderURLs: [sharedFolder, secondFolder],
            name: "Monorepo View",
            fileURL: fileURLForWorkspace
        )
        XCTAssertEqual(monorepo.provenance, .created)
        XCTAssertEqual(monorepo.workspace.repoPaths.count, 2)
        XCTAssertEqual(monorepo.workspace.lifecycleKind, .saved)

        try await waitUntil { catalogStore.menuEntries().count == 3 }
        let menuIDs = Set(catalogStore.menuEntries().map(\.id))
        XCTAssertEqual(menuIDs, [first.workspace.id, distinct.workspace.id, monorepo.workspace.id])
        XCTAssertTrue(catalogStore.menuEntries().allSatisfy { $0.lifecycleKind == .saved })
    }

    #if DEBUG
        func testTwoWindowsOnSameWorkspaceShareSingleWorkspaceRuntimeAndDetachCleanly() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }

            let repoDir = fixture.root.appendingPathComponent("shared-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
            let sentinel = repoDir.appendingPathComponent("SharedViewport.swift")
            try Data("struct SharedViewport {}".utf8).write(to: sentinel)

            let runtime = fixture.makeRuntime()
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            let workspace = WorkspaceModel(
                name: "Shared Runtime Workspace",
                repoPaths: [repoDir.path],
                isSavedWorkspace: true
            )
            let created = try await fixture.create(workspace, in: runtime)
            XCTAssertEqual(created.disposition, .applied)

            let snapshot = await runtime.workspaceStore.snapshot()
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }

            let window1 = WindowState(domainRuntime: runtime)
            let window2 = WindowState(domainRuntime: runtime)
            XCTAssertTrue(window1.workspaceRuntimeRegistry === window2.workspaceRuntimeRegistry)

            let w1Projected = await window1.domainWorkspacePresentationBridgeForTesting?.waitUntilProjected(through: snapshot.publicationSequence)
            let w2Projected = await window2.domainWorkspacePresentationBridgeForTesting?.waitUntilProjected(through: snapshot.publicationSequence)
            XCTAssertEqual(w1Projected, true)
            XCTAssertEqual(w2Projected, true)

            let target1 = try XCTUnwrap(window1.workspaceManager.workspace(withID: workspace.id))
            let target2 = try XCTUnwrap(window2.workspaceManager.workspace(withID: workspace.id))
            _ = await window1.workspaceManager.switchWorkspace(to: target1, saveState: false, reason: "sharedRuntimeTest")
            _ = await window2.workspaceManager.switchWorkspace(to: target2, saveState: false, reason: "sharedRuntimeTest")

            await window1.awaitWorkspaceRuntimeSyncForTesting()
            await window2.awaitWorkspaceRuntimeSyncForTesting()

            let runtime1 = try XCTUnwrap(window1.activeWorkspaceRuntime)
            let runtime2 = try XCTUnwrap(window2.activeWorkspaceRuntime)
            XCTAssertTrue(runtime1 === runtime2, "Two windows viewing the same workspace must attach to the exact same WorkspaceRuntime")
            XCTAssertTrue(runtime1.fileContextStore === runtime2.fileContextStore)
            XCTAssertTrue(runtime1.searchService === runtime2.searchService)
            XCTAssertTrue(window1.workspaceFilesViewModel.workspaceFileContextStore === runtime1.fileContextStore)
            XCTAssertTrue(window2.workspaceFilesViewModel.workspaceFileContextStore === runtime1.fileContextStore)
            XCTAssertTrue(window1.workspaceSearchService === runtime1.searchService)
            XCTAssertTrue(window2.workspaceSearchService === runtime1.searchService)
            let rootKey = window1.workspaceFilesViewModel.rootKey(forPath: repoDir.path)
            let firstRoot = try XCTUnwrap(window1.workspaceFilesViewModel.workspaceFileContextRootsByRootKey[rootKey])
            let secondRoot = try XCTUnwrap(window2.workspaceFilesViewModel.workspaceFileContextRootsByRootKey[rootKey])
            XCTAssertEqual(firstRoot.id, secondRoot.id)
            let attachedWindows = await runtime.workspaceRuntimeRegistry.attachedWindowIDs(for: workspace.id)
            XCTAssertEqual(attachedWindows, [window1.windowID, window2.windowID])

            let otherDir = fixture.root.appendingPathComponent("other-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
            let otherWorkspace = WorkspaceModel(name: "Other Workspace", repoPaths: [otherDir.path], isSavedWorkspace: true)
            _ = try await fixture.create(otherWorkspace, in: runtime)
            let revision = await runtime.workspaceStore.snapshot().publicationSequence
            let projected = await window1.domainWorkspacePresentationBridgeForTesting?.waitUntilProjected(through: revision)
            XCTAssertEqual(projected, true)
            let other = try XCTUnwrap(window1.workspaceManager.workspace(withID: otherWorkspace.id))
            let switched = await window1.workspaceManager.switchWorkspace(to: other, saveState: false)
            XCTAssertTrue(switched.didSwitch)
            XCTAssertFalse(window1.workspaceFileContextStore === window2.workspaceFileContextStore)
            let movedSearch = try await window1.mcpServer.workspaceSearch(
                "SharedViewport.swift", .path, false, true, 10, 10, nil, [], [], 0, false, false, false, .visibleWorkspace
            )
            XCTAssertTrue((movedSearch.paths ?? []).isEmpty)
            let returned = await window1.workspaceManager.switchWorkspace(to: target1, saveState: false)
            XCTAssertTrue(returned.didSwitch)
            XCTAssertTrue(window1.workspaceFileContextStore === window2.workspaceFileContextStore)

            // Closing Window 1 keeps the shared WorkspaceRuntime alive for Window 2.
            await window1.domainWorkspacePresentationBridgeForTesting?.stopAndJoinForTesting()
            await window1.tearDown()
            XCTAssertNil(window1.activeWorkspaceRuntime)
            let afterW1Close = await runtime.workspaceRuntimeRegistry.attachedWindowIDs(for: workspace.id)
            XCTAssertEqual(afterW1Close, [window2.windowID])
            let stillActiveAfterW1Close = await runtime.workspaceRuntimeRegistry.isWorkspaceActive(workspace.id)
            XCTAssertTrue(stillActiveAfterW1Close)
            let survivingRoots = await window2.workspaceFileContextStore.rootRecords(forRootFolderPaths: [repoDir.path])
            XCTAssertEqual(survivingRoots.map(\.id), [secondRoot.id])
            let survivingSearch = try await window2.mcpServer.workspaceSearch(
                "SharedViewport.swift", .path, false, true, 10, 10, nil, [], [], 0, false, false, false, .visibleWorkspace
            )
            XCTAssertEqual(survivingSearch.paths?.map { URL(fileURLWithPath: $0).lastPathComponent }, [sentinel.lastPathComponent])

            // Closing Window 2 detaches the final viewport and deactivates the workspace runtime.
            await window2.domainWorkspacePresentationBridgeForTesting?.stopAndJoinForTesting()
            await window2.tearDown()
            XCTAssertNil(window2.activeWorkspaceRuntime)
            let remainingWindows = await runtime.workspaceRuntimeRegistry.attachedWindowIDs(for: workspace.id)
            XCTAssertTrue(remainingWindows.isEmpty)
            try await AsyncTestWait.waitUntil("idle Agent hosts release the workspace runtime after both windows close") {
                await !runtime.workspaceRuntimeRegistry.isWorkspaceActive(workspace.id)
            }
            if let registry = window2.workspaceRuntimeRegistry {
                let remainingRuntime = await registry.runtime(for: workspace.id)
                XCTAssertNil(remainingRuntime)
            }
        }
    #endif

    #if DEBUG
        func testColdChooserRendersMetadataBeforeFullProjectionAndResolvesOnlyAcceptedRows() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let tab = ComposeTabState(name: "Draft", promptText: "Keep this prompt")
            let project = WorkspaceModel(
                name: "Project", repoPaths: [fixture.root.path], isSavedWorkspace: true,
                composeTabs: [tab], activeComposeTabID: tab.id
            )
            let missing = WorkspaceModel(
                name: "Missing", repoPaths: [fixture.root.appendingPathComponent("absent").path],
                lastUsed: .distantFuture, isSavedWorkspace: true
            )
            let hidden = WorkspaceModel(name: "Hidden", repoPaths: [], isHiddenInMenus: true, isSavedWorkspace: true)
            let writer = fixture.makeRuntime()
            let others = (0 ..< 122).map { index in
                WorkspaceModel(
                    name: "Archive \(index)", repoPaths: [fixture.root.path], lastUsed: .distantPast,
                    currentPromptText: String(repeating: "Long prompt ", count: 1000), isSavedWorkspace: true
                )
            }
            for model in [project, missing, hidden] + others {
                let created = try await fixture.create(model, in: writer)
                XCTAssertEqual(created.disposition, .applied)
            }

            _ = await writer.shutdown()
            let runtime = fixture.makeRuntime()
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            await runtime.workspaceStore.testSetBeforeBootstrapPersistence {
                for await _ in gate.stream {}
            }
            let store = WorkspaceCatalogStore(store: runtime.workspaceStore)
            let window = makeBridgedWindow(windowID: -931, runtime: runtime, catalogStore: store)
            let manager = window.manager
            defer {
                window.bridge.stop()
                manager.prepareForWindowClose()
                store.stop()
            }
            let start = ContinuousClock.now
            window.bridge.start()
            try await waitUntil { manager.initialChooser != nil }
            let initial = try XCTUnwrap(manager.initialChooser)
            XCTAssertEqual(initial.entries.count, 123)
            XCTAssertFalse(store.isBootstrapped)
            XCTAssertEqual(store.decodedCacheMissesForTesting, 0)
            XCTAssertTrue(manager.workspaces.isEmpty)
            XCTAssertFalse(manager.hasAcceptedDomainCatalogForRestoration)
            var consumed: WorkspaceChooserConsumption?
            manager.setWorkspaceChooserConsumptionHandlerForTesting { consumed = $0 }
            for query in [WorkspaceChooserQuery.compact(maxRecent: 1), .expanded(collection: .saved, searchText: "Pro")] {
                consumed = nil
                _ = WorkspaceChooserResultsView(workspaceManager: manager, query: query, onOpenWorkspace: { _ in }).body
                XCTAssertEqual(consumed?.kind, .ready)
                XCTAssertEqual(consumed?.orderedIDs, [project.id])
            }
            print("125 workspaces, cold bridge to compact and expanded chooser rows: \(ContinuousClock.now - start)")
            let row = try XCTUnwrap(initial.entries.first { $0.id == project.id })
            let selection = Task { await initial.resolve(row) }
            try await waitUntil { window.bridge.initialProjectionWaiterCountForTesting == 1 }
            gate.continuation.finish()
            let resolved = await selection.value
            XCTAssertEqual(resolved?.composeTabs.first?.promptText, "Keep this prompt")
            XCTAssertNil(manager.initialChooser)
            XCTAssertTrue(manager.hasAcceptedDomainCatalogForRestoration)
            window.bridge.stop()
            let retired = await initial.resolve(row)
            XCTAssertNil(retired)
            _ = await runtime.shutdown()
        }

        func testMultipleWindowsShareSingleCatalogDecodeCache() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }

            let runtime = fixture.makeRuntime()
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            var createdIDs: [UUID] = []
            for index in 0 ..< 25 {
                let model = WorkspaceModel(
                    name: "Shared Catalog Workspace \(index)",
                    repoPaths: ["/Users/dev/shared-\(index)"],
                    isSavedWorkspace: true
                )
                let outcome = try await fixture.create(model, in: runtime)
                XCTAssertEqual(outcome.disposition, .applied)
                createdIDs.append(model.id)
            }

            let catalogStore = WorkspaceCatalogStore(store: runtime.workspaceStore)
            defer { catalogStore.stop() }
            await catalogStore.awaitLoaded()
            catalogStore.resetDecodedCacheMetricsForTesting()

            let initialSnapshot = await runtime.workspaceStore.snapshot()
            XCTAssertEqual(initialSnapshot.workspaces.count, 25)

            // Window 1 populates the shared canonical decode cache once per workspace.
            let window1 = makeBridgedWindow(windowID: -901, runtime: runtime, catalogStore: catalogStore)
            defer { window1.manager.prepareForWindowClose() }
            window1.bridge.start()
            let w1Projected = await window1.bridge.waitUntilProjected(through: initialSnapshot.publicationSequence)
            XCTAssertTrue(w1Projected)
            XCTAssertEqual(window1.manager.workspaces.count, 25)
            XCTAssertEqual(catalogStore.decodedCacheMissesForTesting, 25)
            XCTAssertEqual(catalogStore.decodedCacheHitsForTesting, 0)

            // Windows 2 and 3 reuse the shared decode cache with zero redundant JSON decodes.
            let window2 = makeBridgedWindow(windowID: -902, runtime: runtime, catalogStore: catalogStore)
            defer { window2.manager.prepareForWindowClose() }
            let window3 = makeBridgedWindow(windowID: -903, runtime: runtime, catalogStore: catalogStore)
            defer { window3.manager.prepareForWindowClose() }
            window2.bridge.start()
            window3.bridge.start()
            let w2Projected = await window2.bridge.waitUntilProjected(through: initialSnapshot.publicationSequence)
            let w3Projected = await window3.bridge.waitUntilProjected(through: initialSnapshot.publicationSequence)
            XCTAssertTrue(w2Projected)
            XCTAssertTrue(w3Projected)
            XCTAssertEqual(window2.manager.workspaces.count, 25)
            XCTAssertEqual(window3.manager.workspaces.count, 25)
            XCTAssertEqual(
                catalogStore.decodedCacheMissesForTesting,
                25,
                "Subsequent windows must reuse shared decoded models instead of decoding the catalog again"
            )
            XCTAssertEqual(catalogStore.decodedCacheHitsForTesting, 50)

            // Mutating one workspace converges all 3 live windows and repopulates the shared cache.
            let targetID = try XCTUnwrap(createdIDs.first)
            let renamed = await catalogStore.rename(workspaceID: targetID, newName: "Renamed Shared Workspace")
            XCTAssertEqual(renamed.disposition, .applied)

            let postRenameSnapshot = await runtime.workspaceStore.snapshot()
            let w1Updated = await window1.bridge.waitUntilProjected(through: postRenameSnapshot.publicationSequence)
            let w2Updated = await window2.bridge.waitUntilProjected(through: postRenameSnapshot.publicationSequence)
            let w3Updated = await window3.bridge.waitUntilProjected(through: postRenameSnapshot.publicationSequence)
            XCTAssertTrue(w1Updated)
            XCTAssertTrue(w2Updated)
            XCTAssertTrue(w3Updated)
            XCTAssertEqual(window1.manager.workspace(withID: targetID)?.name, "Renamed Shared Workspace")
            XCTAssertEqual(window2.manager.workspace(withID: targetID)?.name, "Renamed Shared Workspace")
            XCTAssertEqual(window3.manager.workspace(withID: targetID)?.name, "Renamed Shared Workspace")

            let missesBeforeWindow4 = catalogStore.decodedCacheMissesForTesting
            let hitsBeforeWindow4 = catalogStore.decodedCacheHitsForTesting
            XCTAssertGreaterThanOrEqual(missesBeforeWindow4, 26)
            XCTAssertLessThanOrEqual(missesBeforeWindow4, 28, "Only the single mutated workspace may miss across the 3 concurrent windows")

            // Window 4 opening after the rename gets 100% cache hits including the renamed workspace.
            let window4 = makeBridgedWindow(windowID: -904, runtime: runtime, catalogStore: catalogStore)
            defer { window4.manager.prepareForWindowClose() }
            window4.bridge.start()
            let w4Projected = await window4.bridge.waitUntilProjected(through: postRenameSnapshot.publicationSequence)
            XCTAssertTrue(w4Projected)
            XCTAssertEqual(window4.manager.workspace(withID: targetID)?.name, "Renamed Shared Workspace")
            XCTAssertEqual(catalogStore.decodedCacheMissesForTesting, missesBeforeWindow4)
            XCTAssertEqual(catalogStore.decodedCacheHitsForTesting, hitsBeforeWindow4 + 25)

            await window1.bridge.stopAndJoinForTesting()
            await window2.bridge.stopAndJoinForTesting()
            await window3.bridge.stopAndJoinForTesting()
            await window4.bridge.stopAndJoinForTesting()
        }
    #endif

    func testAuthorityBackedBridgedWindowIgnoresLegacyDiskReloadNotifications() async throws {
        let fixture = try CatalogStoreRuntimeFixture()
        defer { fixture.remove() }

        let runtime = fixture.makeRuntime()
        try await runtime.start()
        defer { Task { _ = await runtime.shutdown() } }

        let model = WorkspaceModel(name: "Bridged Window", repoPaths: ["/Users/dev/bridged"], isSavedWorkspace: true)
        let created = try await fixture.create(model, in: runtime)
        XCTAssertEqual(created.disposition, .applied)

        let catalogStore = WorkspaceCatalogStore(store: runtime.workspaceStore)
        defer { catalogStore.stop() }
        await catalogStore.awaitLoaded()

        let window = makeBridgedWindow(windowID: -910, runtime: runtime, catalogStore: catalogStore)
        defer { window.manager.prepareForWindowClose() }
        window.bridge.start()
        let snapshot = await runtime.workspaceStore.snapshot()
        let projected = await window.bridge.waitUntilProjected(through: snapshot.publicationSequence)
        XCTAssertTrue(projected)

        XCTAssertNil(window.manager.reloadWorkspacesTask)
        XCTAssertNil(window.manager.reloadPresetsTask)

        let peerManagerID = UUID()
        NotificationCenter.default.post(
            name: .workspaceListDidChange,
            object: nil,
            userInfo: ["managerID": peerManagerID]
        )
        NotificationCenter.default.post(
            name: .workspacePresetsDidChange,
            object: nil,
            userInfo: ["managerID": peerManagerID]
        )
        await Task.yield()

        XCTAssertNil(
            window.manager.reloadWorkspacesTask,
            "Authority-backed bridged windows must not launch legacy disk catalog reloads on .workspaceListDidChange"
        )
        XCTAssertNil(
            window.manager.reloadPresetsTask,
            "Authority-backed bridged windows must not launch legacy disk preset reloads on .workspacePresetsDidChange"
        )

        #if DEBUG
            await window.bridge.stopAndJoinForTesting()
        #else
            window.bridge.stop()
        #endif
    }

    private func makeBridgedWindow(
        windowID: Int,
        runtime: MCPDomainRuntime,
        catalogStore: WorkspaceCatalogStore
    ) -> (manager: WorkspaceManagerViewModel, bridge: DomainWorkspacePresentationBridge) {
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
        let client = DomainWorkspaceAuthorityClient(
            store: runtime.workspaceStore,
            windowID: windowID,
            metadataPathPolicy: runtime.configuration.metadataPathPolicy
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            domainWorkspaceAuthorityClient: client,
            workspaceCatalogStore: catalogStore,
            workspaceActivityCoordinator: WorkspaceActivityCoordinator(),
            performInitialWorkspaceActivation: false
        )
        let bridge = DomainWorkspacePresentationBridge(
            workspaceManager: manager,
            client: client,
            catalogStore: catalogStore
        )
        manager.installDomainCatalogRefresh(
            request: { [weak bridge] isRetry in bridge?.requestCatalogRefresh(isRetry: isRetry) },
            cancel: { [weak bridge] in bridge?.cancelCatalogRefresh() },
            awaitRefresh: { [weak bridge] in await bridge?.refreshForAgentAdmission() ?? false }
        )
        return (manager, bridge)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Timed out waiting for WorkspaceCatalogStore convergence")
    }

    #if DEBUG
        func testDomainRuntimeShutdownEvictsAndTearsDownCompositionCatalogAndRegistry() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }

            let runtime = fixture.makeRuntime()
            try await runtime.start()
            let runtimeID = runtime.identity.runtimeID

            let catalogStore = AppDomainRuntimeComposition.shared.workspaceCatalogStore(for: runtime)
            let registry = AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: runtime)
            catalogStore.start()
            await catalogStore.awaitLoaded()
            let lease = await registry.acquire(workspaceID: UUID(), viewportID: .headless(UUID()))
            let active = await registry.activeWorkspaceIDs()
            XCTAssertEqual(active, [lease.workspaceID])
            XCTAssertTrue(AppDomainRuntimeComposition.shared.hasCachedCatalogStoreForTesting(runtimeID: runtimeID))
            XCTAssertTrue(AppDomainRuntimeComposition.shared.hasCachedWorkspaceRuntimeRegistryForTesting(runtimeID: runtimeID))

            _ = await runtime.shutdown()

            XCTAssertFalse(
                AppDomainRuntimeComposition.shared.hasCachedCatalogStoreForTesting(runtimeID: runtimeID),
                "Shutting down MCPDomainRuntime must evict its WorkspaceCatalogStore"
            )
            XCTAssertFalse(
                AppDomainRuntimeComposition.shared.hasCachedWorkspaceRuntimeRegistryForTesting(runtimeID: runtimeID),
                "Shutting down MCPDomainRuntime must evict and shut down its WorkspaceRuntimeRegistry"
            )
            let activeAfterShutdown = await registry.activeWorkspaceIDs()
            XCTAssertTrue(activeAfterShutdown.isEmpty)
        }

        func testDecodedModelCacheEnforcesEntryAndDecodedByteBoundsAndEvictsOnMutationAndStop() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }

            let runtime = fixture.makeRuntime()
            try await runtime.start()
            defer { Task { _ = await runtime.shutdown() } }

            var models: [WorkspaceModel] = []
            for index in 0 ..< 4 {
                let model = WorkspaceModel(
                    name: "Bounded Workspace \(index)",
                    repoPaths: ["/Users/dev/bounded-\(index)"],
                    isSavedWorkspace: true
                )
                let created = try await fixture.create(model, in: runtime)
                XCTAssertEqual(created.disposition, .applied)
                models.append(model)
            }

            let catalogStore = WorkspaceCatalogStore(store: runtime.workspaceStore)
            defer { catalogStore.stop() }
            await catalogStore.awaitLoaded()

            let snapshot = await runtime.workspaceStore.snapshot()
            let snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0) })
            let preparation = WorkspaceFileDecodeCache.shared.documentPreparation

            // 1. Entry bound evicts least-recently-used decoded models.
            catalogStore.setDecodedCacheLimitsForTesting(maxEntries: 2, maxDecodedBytes: 32 * 1024 * 1024)
            let orderedRecords = try models.map { try XCTUnwrap(snapshotsByID[$0.id]) }
            let prepared = try await preparation.decode(orderedRecords)
            XCTAssertFalse(prepared.wasOnMainThread)
            XCTAssertTrue(prepared.failedIDs.isEmpty)
            XCTAssertEqual(prepared.decodedByteCosts.count, orderedRecords.count)
            catalogStore.storeDecodedModels(prepared, for: orderedRecords)
            var stats = catalogStore.decodedCacheStatsForTesting()
            XCTAssertEqual(stats.entries, 2)
            XCTAssertEqual(stats.orderCount, 2)
            XCTAssertNil(catalogStore.cachedDecodedModel(
                workspaceID: orderedRecords[0].document.workspaceID,
                contentDigest: orderedRecords[0].document.contentDigest,
                fileURL: orderedRecords[0].document.fileURL
            ))
            XCTAssertNotNil(catalogStore.cachedDecodedModel(
                workspaceID: orderedRecords[3].document.workspaceID,
                contentDigest: orderedRecords[3].document.contentDigest,
                fileURL: orderedRecords[3].document.fileURL
            ))

            // 2. Decoded byte bound caps retained models independently of entry count.
            let singleCost = WorkspaceFileDecodeCache.estimatedDecodedHeapBytes(
                for: models[3],
                inputByteCount: orderedRecords[3].document.documentBytes.count
            )
            catalogStore.setDecodedCacheLimitsForTesting(maxEntries: 64, maxDecodedBytes: singleCost + singleCost / 2)
            XCTAssertEqual(prepared.decodedByteCosts[models[3].id], singleCost)
            catalogStore.storeDecodedModels(prepared, for: [orderedRecords[2], orderedRecords[3]])
            stats = catalogStore.decodedCacheStatsForTesting()
            XCTAssertEqual(stats.entries, 1)
            XCTAssertLessThanOrEqual(stats.decodedBytes, singleCost + singleCost / 2)

            // 3. Authoritative mutation that changes content immediately evicts the superseded model.
            let mutatedID = orderedRecords[3].document.workspaceID
            let renamed = await catalogStore.rename(workspaceID: mutatedID, newName: "Bounded Workspace 3 Renamed")
            XCTAssertEqual(renamed.disposition, .applied)
            XCTAssertEqual(catalogStore.decodedCacheStatsForTesting().entries, 0)
            XCTAssertEqual(catalogStore.decodedCacheStatsForTesting().decodedBytes, 0)

            // 4. A content-preserving save (revisions advance, digest and fileURL unchanged)
            // must keep the cached decoded model instead of forcing a needless re-decode.
            var dirtyModel = models[3]
            dirtyModel.name = "Bounded Workspace 3 Working"
            let dirtyBytes = try JSONEncoder().encode(dirtyModel)
            let dirtyURL = try XCTUnwrap(catalogStore.entry(id: mutatedID)?.fileURL)
            let dirtyDoc = try DomainWorkspaceDocument.decode(documentBytes: dirtyBytes, fileURL: dirtyURL)
            let workingOutcome = await runtime.workspaceStore.execute(.init(
                operationID: UUID(),
                origin: .standalone,
                command: .replaceWorkingDocument(dirtyDoc)
            ))
            XCTAssertEqual(workingOutcome.disposition, .applied)
            let workingSnapshot = try XCTUnwrap(workingOutcome.workspace)
            try await waitUntil { catalogStore.entry(id: mutatedID)?.revisions == workingSnapshot.revisions }

            catalogStore.setDecodedCacheLimitsForTesting(maxEntries: 64, maxDecodedBytes: 32 * 1024 * 1024)
            let working = try await preparation.decode([workingSnapshot])
            catalogStore.storeDecodedModels(working, for: [workingSnapshot])
            XCTAssertEqual(catalogStore.decodedCacheStatsForTesting().entries, 1)

            let saveOutcome = await runtime.workspaceStore.execute(.init(
                operationID: UUID(),
                origin: .standalone,
                command: .saveWorkspaceDocument(workspaceID: mutatedID)
            ))
            XCTAssertEqual(saveOutcome.disposition, .applied)
            let savedSnapshot = try XCTUnwrap(saveOutcome.workspace)
            XCTAssertEqual(savedSnapshot.document.contentDigest, workingSnapshot.document.contentDigest)
            XCTAssertNotEqual(savedSnapshot.revisions, workingSnapshot.revisions)
            try await waitUntil { catalogStore.entry(id: mutatedID)?.revisions == savedSnapshot.revisions }
            XCTAssertEqual(catalogStore.decodedCacheStatsForTesting().entries, 1)
            XCTAssertNotNil(catalogStore.cachedDecodedModel(
                workspaceID: mutatedID,
                contentDigest: savedSnapshot.document.contentDigest,
                fileURL: savedSnapshot.document.fileURL
            ))

            // 5. Stopping the catalog store clears any retained decoded models.
            catalogStore.stop()
            XCTAssertEqual(catalogStore.decodedCacheStatsForTesting().entries, 0)
            XCTAssertEqual(catalogStore.decodedCacheStatsForTesting().decodedBytes, 0)
        }

        func testSharedStoreCodeMapSettingsRespectProcessWideRevisionAcrossWindows() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SharedCodeMapRevisionTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let suiteName = "SharedCodeMapRevisionTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let settings = GlobalSettingsStore(
                defaults: defaults,
                fileStore: GlobalSettingsFileStore(fileURL: tempDir.appendingPathComponent("globalSettings.json"))
            )
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let runtime = fixture.makeRuntime()
            let registry = AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: runtime, settingsStore: settings)
            let headless = await registry.acquire(workspaceID: UUID(), viewportID: .headless(UUID()))
            let headlessStore = headless.runtime.fileContextStore
            let stale = settings.codeMapSettingsSnapshot()
            let sharedStore = AgentHostWorkspaceResources.makeFiles(settingsStore: settings)
            let filesWindow1 = WorkspaceFilesViewModel(workspaceFileContextStore: sharedStore, settingsStore: settings)
            filesWindow1.bindGlobalCodeMapsSetting(settings)

            // Window 1 toggles code maps off and on twice, advancing the shared revision.
            settings.setCodeMapsGloballyDisabled(true, commit: false)
            settings.setCodeMapsGloballyDisabled(false, commit: false)
            settings.setCodeMapsGloballyDisabled(true, commit: false)
            try await AsyncTestWait.waitUntil("shared store receives disabled=true from Window 1") {
                await sharedStore.codeMapsGloballyDisabled
            }

            filesWindow1.globalCodeMapsSettingCancellable?.cancel()
            settings.setNonGitCodeMapsEnabled(true, commit: false)
            try await AsyncTestWait.waitUntil("headless runtime receives both CodeMap preferences") {
                let disabled = await headlessStore.codeMapsGloballyDisabled
                let nonGit = await headlessStore.nonGitCodeMapsEnabled
                return disabled && nonGit
            }
            let lateStore = AgentHostWorkspaceResources.makeFiles(settingsStore: settings)
            await lateStore.applyCodeMapSettings(stale)
            let lateDisabled = await lateStore.codeMapsGloballyDisabled
            let lateNonGit = await lateStore.nonGitCodeMapsEnabled
            XCTAssertTrue(lateDisabled)
            XCTAssertTrue(lateNonGit)
            _ = await runtime.shutdown()
            // Window 2 opens later on the exact same shared store; toggling from Window 2 must not be dropped.
            let filesWindow2 = WorkspaceFilesViewModel(workspaceFileContextStore: sharedStore, settingsStore: settings)
            filesWindow2.bindGlobalCodeMapsSetting(settings)
            defer { filesWindow2.globalCodeMapsSettingCancellable?.cancel() }
            settings.setCodeMapsGloballyDisabled(false, commit: false)
            try await AsyncTestWait.waitUntil("shared store receives disabled=false after Window 2 binds") {
                await !sharedStore.codeMapsGloballyDisabled
            }
        }
    #endif

    func testAllowsEmptyChooserTargetWindowCoversWorkspaceCatalogActionsOnly() {
        for action in ["list", "switch", "create", "hide", "unhide", "delete"] {
            XCTAssertTrue(
                ServerNetworkManager.allowsEmptyChooserTargetWindow(
                    toolName: MCPGlobalToolName.manageWorkspaces,
                    args: ["action": .string(action)]
                ),
                "manage_workspaces action=\(action) must be allowed against an empty chooser window"
            )
        }
        for action in ["add_folder", "remove_folder", "list_tabs", "select_tab", "create_tab", "close_tab"] {
            XCTAssertFalse(
                ServerNetworkManager.allowsEmptyChooserTargetWindow(
                    toolName: MCPGlobalToolName.manageWorkspaces,
                    args: ["action": .string(action)]
                ),
                "manage_workspaces action=\(action) requires an active workspace"
            )
        }
        XCTAssertFalse(
            ServerNetworkManager.allowsEmptyChooserTargetWindow(
                toolName: MCPWindowToolName.getFileTree,
                args: ["type": .string("roots")]
            )
        )
    }
}

#if DEBUG
    @MainActor
    final class AgentFolderCatalogTests: XCTestCase {
        private typealias Client = DomainWorkspaceAuthorityClient

        func testCreationPreservesProvenAbsentWorkspacesAcrossRestart() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let first = try await seedWorkspace("First", in: fixture)
            let second = try await seedWorkspace("Second", in: fixture)
            // Leave both catalog entries and clean journals intact, as when temporary parents vanish.
            for workspace in [first, second] {
                try FileManager.default.removeItem(at: workspace.url.deletingLastPathComponent())
            }
            let client = Client(store: fixture.makeRuntime().workspaceStore, windowID: -12062)
            let before = await client.store.catalogSummarySnapshot()
            XCTAssertEqual(before.unavailableWorkspaceIDs, [first.id, second.id])

            let approved = try await client.planAgentFolder(fixture.root.path).get()
            let creation = try XCTUnwrap(approved.creation)
            let result = try await client.resolveAgentFolder(
                fixture.root.path, approved: approved, fileURL: fixture.workspaceURL(for:), canDispatch: { true }
            )
            XCTAssertEqual(result, .resolved(creation.id))
            let after = await client.store.catalogSummarySnapshot()
            XCTAssertEqual(after.entries.count, before.entries.count + 1)
            XCTAssertEqual(after.unavailableWorkspaceIDs, before.unavailableWorkspaceIDs)
            let restarted = await fixture.makeRuntime().workspaceStore.snapshot()
            XCTAssertEqual(restarted.unavailableWorkspaceIDs, before.unavailableWorkspaceIDs)
            XCTAssertEqual(restarted.workspaces.map(\.document.workspaceID), [creation.id])
        }

        func testMalformedDocumentBlocksOnlyCreationAndDoesNotMaskInvalidFolder() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let absent = try await seedWorkspace("Absent", in: fixture)
            let broken = try await seedWorkspace("Broken", in: fixture)
            let existing = try await seedWorkspace("Existing", in: fixture)
            try FileManager.default.removeItem(at: absent.url.deletingLastPathComponent())
            try Data("{".utf8).write(to: broken.url)
            let client = Client(store: fixture.makeRuntime().workspaceStore, windowID: -12062)
            let before = await client.store.catalogSummarySnapshot()
            XCTAssertEqual(before.unavailableWorkspaceIDs, [absent.id, broken.id])
            guard case .failure(.catalogIncomplete) = await client.planAgentFolder(fixture.root.path) else {
                return XCTFail("A single unreadable workspace must veto creation")
            }
            let invalid = fixture.root.appendingPathComponent("missing").path
            guard case .failure(.folderUnavailable) = await client.planAgentFolder(invalid) else {
                return XCTFail("The requested folder itself is missing")
            }
            let refused = try await client.resolveAgentFolder(fixture.root.path, fileURL: fixture.workspaceURL(for:), canDispatch: { true })
            XCTAssertEqual(refused, .unavailable)
            let match = try await client.planAgentFolder(fixture.workspacesRoot.path).get()
            XCTAssertEqual(match.destination?.id, existing.id)
            let after = await client.store.catalogSummarySnapshot()
            XCTAssertEqual(after.entries.map(\.workspaceID), [existing.id])
            XCTAssertEqual(after.catalogRevision, before.catalogRevision)
        }

        func testReadOnlyCatalogRefusesCreationAsCatalogUnavailable() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let runtime = fixture.makeRuntime()
            let saved = WorkspaceModel(name: "Saved", repoPaths: [], isSavedWorkspace: true)
            let outcome = try await fixture.create(saved, in: runtime)
            XCTAssertEqual(outcome.disposition, .applied)
            let directory = DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: runtime.configuration.profileIdentifier)
            let catalog = fixture.root.appendingPathComponent(directory).appendingPathComponent("workspace-catalog.json")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
            json["version"] = 999
            try JSONSerialization.data(withJSONObject: json).write(to: catalog, options: .atomic)

            let client = Client(store: fixture.makeRuntime().workspaceStore, windowID: -12062)
            let summary = await client.store.catalogSummarySnapshot()
            XCTAssertTrue(summary.isBootstrapped)
            XCTAssertFalse(summary.health.acceptsMutations)
            guard case .failure(.catalogUnavailable) = await client.planAgentFolder(fixture.root.path) else {
                return XCTFail("A future catalog is not a missing folder or an incomplete member list")
            }
        }

        func testCreationGateRechecksAbsentParentAndDocumentAfterApproval() async throws {
            for restoreDocument in [false, true] {
                let fixture = try CatalogStoreRuntimeFixture()
                defer { fixture.remove() }
                let missing = try await seedWorkspace("Unrelated", in: fixture)
                let bytes = try Data(contentsOf: missing.url)
                let parent = missing.url.deletingLastPathComponent()
                try FileManager.default.removeItem(at: parent)
                var client = Client(store: fixture.makeRuntime().workspaceStore, windowID: -12062)
                let before = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(before.unavailableWorkspaceIDs, [missing.id])
                let approved = try await client.planAgentFolder(fixture.root.path).get()
                let creation = try XCTUnwrap(approved.creation)
                client.commandWillExecuteForTesting = { _ in
                    do {
                        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                        if restoreDocument { try bytes.write(to: missing.url) }
                    } catch { XCTFail(String(describing: error)) }
                }
                let result = try await client.resolveAgentFolder(
                    fixture.root.path, approved: approved, fileURL: fixture.workspaceURL(for:), canDispatch: { true }
                )
                XCTAssertTrue(FileManager.default.fileExists(atPath: parent.path), "Must reach the command boundary")
                XCTAssertEqual(FileManager.default.fileExists(atPath: missing.url.path), restoreDocument)
                XCTAssertEqual(result, .unavailable)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workspaceURL(for: creation).path))
                let after = await client.store.catalogSummarySnapshot()
                XCTAssertEqual(after.entries.count, before.entries.count)
                XCTAssertEqual(after.catalogRevision, before.catalogRevision)
            }
        }

        func testFolderPlanRefusalsReachSessionAdminClientsAsJSON() throws {
            let cases: [(Client.AgentFolderPlanRefusal, String, String)] = [
                (.folderUnavailable, "workspace_folder_unavailable", "A required workspace folder is unavailable."),
                (.catalogUnavailable, "workspace_catalog_unavailable", "The saved workspace catalog is not ready or is read-only."),
                (
                    .catalogIncomplete, "workspace_catalog_incomplete",
                    "Some saved workspaces cannot be read, so a new workspace cannot safely be created for this folder. "
                        + "Open by workspace_id or repair the unavailable workspaces."
                ),
                (.cancelled, "workspace_open_caller_ineligible", "The requesting Agent session is no longer eligible to open this workspace.")
            ]
            for (refusal, reason, detail) in cases {
                let value = try OverseerWorkspaceOpen.folderPlanRefusal(refusal)
                let blocks = SessionAdminToolOutputFormatter.format(args: ["op": .string("open_workspace")], value: value)
                guard case let .text(text, _, _) = try XCTUnwrap(blocks.first) else { return XCTFail("Expected JSON text") }
                let fields = try JSONDecoder().decode([String: String].self, from: Data(text.utf8))
                XCTAssertEqual(fields, ["status": "refused", "reason": reason, "detail": detail])
            }
        }

        func testCancellationDuringApprovedFolderRecheckPropagates() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let client = Client(store: fixture.makeRuntime().workspaceStore, windowID: -12062)
            let approved = try await client.planAgentFolder(fixture.root.path).get()
            let proposed = try XCTUnwrap(approved.creation)
            try await Task { @MainActor in
                do {
                    _ = try await client.resolveAgentFolder(
                        fixture.root.path, approved: approved, fileURL: fixture.workspaceURL(for:), canDispatch: {
                            withUnsafeCurrentTask { $0?.cancel() }
                            return true
                        }
                    )
                    XCTFail("A cancelled recheck must not be reported as an unavailable workspace")
                } catch is CancellationError {}
            }.value
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workspaceURL(for: proposed).path))
        }

        func testCancelledFolderPlanPropagatesCancellationInsteadOfRefusal() async throws {
            let fixture = try CatalogStoreRuntimeFixture()
            defer { fixture.remove() }
            let client = Client(store: fixture.makeRuntime().workspaceStore, windowID: -12062)
            _ = await client.snapshot()
            try await Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                guard case .failure(.cancelled) = await client.planAgentFolder(fixture.root.path) else {
                    return XCTFail("Cancelled planning must not report an invalid folder")
                }
                XCTAssertThrowsError(try OverseerWorkspaceOpen.folderPlanRefusal(.cancelled)) { error in
                    XCTAssertTrue(error is CancellationError)
                }
            }.value
        }

        private func seedWorkspace(_ name: String, in fixture: CatalogStoreRuntimeFixture) async throws -> (id: UUID, url: URL) {
            let model = WorkspaceModel(name: name, repoPaths: [fixture.workspacesRoot.path], isSavedWorkspace: true)
            let outcome = try await fixture.create(model)
            XCTAssertEqual(outcome.disposition, .applied)
            return (model.id, fixture.workspaceURL(for: model))
        }
    }
#endif

private struct CatalogStoreRuntimeFixture {
    let root: URL
    let workspacesRoot: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceCatalogStoreTests-\(UUID().uuidString)", isDirectory: true)
        workspacesRoot = root.appendingPathComponent("Workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func makeRuntime() -> MCPDomainRuntime {
        MCPDomainRuntime(
            configuration: DomainRuntimeConfiguration(
                mode: .app,
                profileIdentifier: "workspace-catalog-store-tests",
                storageDirectory: root,
                workspaceStorageDirectory: workspacesRoot,
                eventDirectory: root.appendingPathComponent("Events", isDirectory: true),
                temporaryDirectory: root.appendingPathComponent("Tmp", isDirectory: true)
            )
        )
    }

    func workspaceURL(for model: WorkspaceModel) -> URL {
        workspacesRoot
            .appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: model.name, id: model.id), isDirectory: true)
            .appendingPathComponent("workspace.json")
    }

    func create(_ model: WorkspaceModel, in runtime: MCPDomainRuntime? = nil) async throws -> DomainCommandOutcome {
        let targetRuntime = runtime ?? makeRuntime()
        let fileURL = workspaceURL(for: model)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(model)
        let document = try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL)
        return await targetRuntime.workspaceStore.execute(.init(
            operationID: UUID(),
            origin: .standalone,
            command: .createWorkspace(document)
        ))
    }
}
