@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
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
}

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

    func create(_ model: WorkspaceModel, in runtime: MCPDomainRuntime? = nil) async throws -> DomainCommandOutcome {
        let targetRuntime = runtime ?? makeRuntime()
        let fileURL = workspacesRoot
            .appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: model.name, id: model.id), isDirectory: true)
            .appendingPathComponent("workspace.json")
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
