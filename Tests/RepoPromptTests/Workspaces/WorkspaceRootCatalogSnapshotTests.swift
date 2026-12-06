import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    final class WorkspaceRootCatalogSnapshotTests: XCTestCase {
        @MainActor
        func testPostActivationWindowTimesOutInsteadOfReturningEmptyConfiguredSnapshot() async throws {
            let rootURL = try makeTemporaryRoot(name: "CatalogHeld")
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Target", repoPaths: [rootURL.path])
            let manager = makeManager(workspaces: [source, target], active: source)
            let gate = RootHydrationSuspensionGate()
            manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == target.id else { return }
                await gate.hold()
            }

            let switchTask = Task { @MainActor in
                await manager.switchWorkspace(to: target, saveState: false, reason: "catalog-test")
            }
            await gate.waitUntilHeld()
            XCTAssertEqual(manager.activeWorkspaceID, target.id)

            do {
                _ = try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .milliseconds(20)
                )
                XCTFail("Configured workspace must not publish an empty snapshot while hydration is held")
            } catch let error as WorkspaceRootCatalogSnapshotError {
                XCTAssertEqual(error, .readinessTimedOut)
            }

            await gate.release()
            let switchResult = await switchTask.value
            XCTAssertTrue(switchResult.didSwitch)
            let snapshot = try await manager.awaitWorkspaceRootCatalogSnapshot(
                workspaceID: target.id,
                timeout: .seconds(1)
            )
            let storeRoots = await manager.fileManager.workspaceFileContextStore.roots()
                .filter { $0.kind == .primaryWorkspace }

            XCTAssertEqual(snapshot.configuredRootPaths, [rootURL.standardizedFileURL.path])
            XCTAssertEqual(snapshot.primaryRoots.map(\.id), storeRoots.map(\.id))
            XCTAssertEqual(snapshot.primaryRoots.map(\.standardizedFullPath), [rootURL.standardizedFileURL.path])
        }

        @MainActor
        func testCancelledCatalogWaitRemovesOnlyItsWaiter() async throws {
            let rootURL = try makeTemporaryRoot(name: "CatalogCancelled")
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Target", repoPaths: [rootURL.path])
            let manager = makeManager(workspaces: [source, target], active: source)
            let gate = RootHydrationSuspensionGate()
            manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == target.id else { return }
                await gate.hold()
            }
            let switchTask = Task { @MainActor in
                await manager.switchWorkspace(to: target, saveState: false, reason: "catalog-cancel-test")
            }
            await gate.waitUntilHeld()
            let cancelledWait = Task { @MainActor in
                try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .seconds(30)
                )
            }
            let survivingWait = Task { @MainActor in
                try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .seconds(30)
                )
            }
            await Task.yield()
            await Task.yield()

            cancelledWait.cancel()
            do {
                _ = try await cancelledWait.value
                XCTFail("Cancelled waiter must throw")
            } catch is CancellationError {
                // Expected.
            }
            await gate.release()
            _ = await switchTask.value
            let survivingSnapshot = try await survivingWait.value
            XCTAssertEqual(survivingSnapshot.workspaceID, target.id)
            XCTAssertEqual(manager.workspaceSearchReadinessWaiterCountForTesting, 0)
        }

        @MainActor
        func testAdditionalLoadedPrimaryRootIsRejectedAsInconsistent() async throws {
            let configuredRoot = try makeTemporaryRoot(name: "CatalogConfigured")
            let extraRoot = try makeTemporaryRoot(name: "CatalogExtra")
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Target", repoPaths: [configuredRoot.path])
            let manager = makeManager(workspaces: [source, target], active: source)

            let result = await manager.switchWorkspace(to: target, saveState: false, reason: "catalog-mismatch-test")
            XCTAssertTrue(result.didSwitch)
            _ = try await manager.fileManager.workspaceFileContextStore.loadRoot(path: extraRoot.path)

            do {
                _ = try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .seconds(1)
                )
                XCTFail("An additional primary root must invalidate exact catalog authority")
            } catch let error as WorkspaceRootCatalogSnapshotError {
                XCTAssertEqual(error, .inconsistentRootProjection)
            }
        }

        @MainActor
        func testGenerationInvalidationSupersedesPendingCatalogWait() async throws {
            let rootURL = try makeTemporaryRoot(name: "CatalogSuperseded")
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Target", repoPaths: [rootURL.path])
            let manager = makeManager(workspaces: [source, target], active: source)
            let gate = RootHydrationSuspensionGate()
            manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == target.id else { return }
                await gate.hold()
            }
            let switchTask = Task { @MainActor in
                await manager.switchWorkspace(to: target, saveState: false, reason: "catalog-supersede-test")
            }
            await gate.waitUntilHeld()
            let waitTask = Task { @MainActor in
                try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .seconds(30)
                )
            }
            await Task.yield()
            await Task.yield()

            await manager.cancelCurrentWorkspaceSwitchAndReturnToSystem()
            do {
                _ = try await waitTask.value
                XCTFail("Invalidating the hydration generation must supersede the pending snapshot")
            } catch let error as WorkspaceRootCatalogSnapshotError {
                XCTAssertEqual(error, .readinessSuperseded)
            }
            XCTAssertEqual(manager.workspaceSearchReadinessWaiterCountForTesting, 0)

            await gate.release()
            _ = await switchTask.value
        }

        @MainActor
        func testGenerationInvalidationAfterRootCaptureUsesCatalogErrorTaxonomy() async throws {
            let rootURL = try makeTemporaryRoot(name: "CatalogPostWaitSuperseded")
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Target", repoPaths: [rootURL.path])
            let manager = makeManager(workspaces: [source, target], active: source)
            let result = await manager.switchWorkspace(
                to: target,
                saveState: false,
                reason: "catalog-post-wait-supersede-test"
            )
            XCTAssertTrue(result.didSwitch)
            manager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting {
                manager.republishReadyRootCatalogWithNextGenerationForTesting()
            }
            addTeardownBlock { @MainActor in
                manager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting(nil)
            }

            do {
                _ = try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .seconds(1)
                )
                XCTFail("Post-wait readiness invalidation must supersede the catalog snapshot")
            } catch let error as WorkspaceRootCatalogSnapshotError {
                XCTAssertEqual(error, .readinessSuperseded)
            } catch {
                XCTFail("Catalog snapshot must not leak an unrelated readiness error: \(error)")
            }
        }

        @MainActor
        func testCancellationAfterRootCaptureDoesNotPublishCatalogSnapshot() async throws {
            let rootURL = try makeTemporaryRoot(name: "CatalogPostCaptureCancellation")
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Target", repoPaths: [rootURL.path])
            let manager = makeManager(workspaces: [source, target], active: source)
            let result = await manager.switchWorkspace(
                to: target,
                saveState: false,
                reason: "catalog-post-capture-cancellation-test"
            )
            XCTAssertTrue(result.didSwitch)
            let gate = RootHydrationSuspensionGate()
            manager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting {
                await gate.hold()
            }
            addTeardownBlock { @MainActor in
                manager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting(nil)
                await gate.release()
            }

            let snapshotTask = Task { @MainActor in
                try await manager.awaitWorkspaceRootCatalogSnapshot(
                    workspaceID: target.id,
                    timeout: .seconds(1)
                )
            }
            await gate.waitUntilHeld()
            snapshotTask.cancel()
            await gate.release()

            do {
                _ = try await snapshotTask.value
                XCTFail("Cancellation after root capture must not publish a catalog snapshot")
            } catch is CancellationError {
                // Expected.
            }
        }

        @MainActor
        func testGenuinelyRootlessWorkspaceProducesSuccessfulEmptySnapshot() async throws {
            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let target = WorkspaceModel(name: "Rootless", repoPaths: [])
            let manager = makeManager(workspaces: [source, target], active: source)

            let result = await manager.switchWorkspace(to: target, saveState: false, reason: "rootless-test")
            XCTAssertTrue(result.didSwitch)
            let snapshot = try await manager.awaitWorkspaceRootCatalogSnapshot(
                workspaceID: target.id,
                timeout: .seconds(1)
            )

            XCTAssertTrue(snapshot.isGenuinelyRootless)
            XCTAssertEqual(snapshot.configuredRootPaths, [])
            XCTAssertEqual(snapshot.primaryRoots, [])
        }

        @MainActor
        func testDetachedRetainedPrimaryRootDoesNotInvalidateActiveWorkspaceCatalogSnapshot() async throws {
            let priorRootURL = try makeTemporaryRoot(name: "CatalogDetachedPrior")
            let targetRootURL = try makeTemporaryRoot(name: "CatalogActiveTarget")
            let priorFileURL = priorRootURL.appendingPathComponent("PriorDetached.txt")
            let targetFileURL = targetRootURL.appendingPathComponent("TargetVisible.txt")
            try "prior workspace content\n".write(to: priorFileURL, atomically: true, encoding: .utf8)
            try "target workspace content\n".write(to: targetFileURL, atomically: true, encoding: .utf8)

            let prior = WorkspaceModel(name: "Prior", repoPaths: [priorRootURL.path])
            let target = WorkspaceModel(name: "Target", repoPaths: [targetRootURL.path])
            let rootless = WorkspaceModel(name: "Rootless", repoPaths: [])
            let manager = makeManager(workspaces: [prior, target, rootless], active: rootless)
            let store = manager.fileManager.workspaceFileContextStore
            let reader = WorkspaceReadableFileService(store: store)

            let priorSwitch = await manager.switchWorkspace(to: prior, saveState: false, reason: "detached-prior-load")
            XCTAssertTrue(priorSwitch.didSwitch)
            let priorLoaded = await store.rootRefs(scope: .visibleWorkspace)
            let priorRoot = try XCTUnwrap(priorLoaded.first)
            let retention = try await store.retainRoots(ids: [priorRoot.id])
            addTeardownBlock { await store.releaseRootRetention(retention) }

            let targetSwitch = await manager.switchWorkspace(to: target, saveState: false, reason: "detached-to-configured")
            XCTAssertTrue(targetSwitch.didSwitch)
            let allLoadedAfterTargetSwitch = await store.rootRefs()
            XCTAssertTrue(
                allLoadedAfterTargetSwitch.contains { $0.id == priorRoot.id },
                "Prior workspace root must stay retained in the store after presentation detach"
            )

            let targetSnapshot = try await manager.awaitWorkspaceRootCatalogSnapshot(
                workspaceID: target.id,
                timeout: .seconds(1)
            )
            let expectedTargetPath = targetRootURL.standardizedFileURL.path
            XCTAssertEqual(targetSnapshot.configuredRootPaths, [expectedTargetPath])
            XCTAssertEqual(targetSnapshot.primaryRoots.map(\.standardizedFullPath), [expectedTargetPath])

            // Representative visible tree, search, and file-read resolution must succeed on the active
            // workspace without leaking or colliding with the prior detached retained root.
            let targetTree = await store.makeCurrentSnapshotFileTreePresentation(
                selection: StoredSelection(),
                request: WorkspaceFileTreePresentationRequest(
                    mode: .full,
                    filePathDisplay: .relative,
                    onlyIncludeRootsWithSelectedFiles: false,
                    includeLegend: false,
                    showCodeMapMarkers: false,
                    rootScope: .visibleWorkspace
                ),
                lookupContext: .visibleWorkspace,
                profile: .mcpRead
            )
            XCTAssertTrue(targetTree.content.contains("TargetVisible.txt"))
            XCTAssertFalse(targetTree.content.contains("PriorDetached.txt"))

            let targetSearchCatalog = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace)
            XCTAssertEqual(targetSearchCatalog.files.map(\.name), ["TargetVisible.txt"])
            let targetSearch = try await StoreBackedWorkspaceSearch.search(
                pattern: "*.txt",
                mode: .path,
                isRegex: false,
                caseInsensitive: true,
                maxPaths: 20,
                paths: [],
                rootScope: .visibleWorkspace,
                store: store,
                workspaceManager: manager
            )
            XCTAssertEqual(targetSearch.paths, [targetFileURL.standardizedFileURL.path])

            let targetRead = try await reader.resolveReadFileRequest("TargetVisible.txt", rootScope: .visibleWorkspace)
            guard case let .workspace(targetMatch) = targetRead else {
                return XCTFail("Expected visible file-read resolution for TargetVisible.txt, got \(targetRead)")
            }
            XCTAssertEqual(targetMatch.file.standardizedRelativePath, "TargetVisible.txt")
            let detachedReadOnTarget = try await reader.resolveReadFileRequest("PriorDetached.txt", rootScope: .visibleWorkspace)
            if case .workspace = detachedReadOnTarget {
                XCTFail("Detached retained root file must not resolve in the active visible workspace")
            }

            let rootlessSwitch = await manager.switchWorkspace(to: rootless, saveState: false, reason: "detached-to-rootless")
            XCTAssertTrue(rootlessSwitch.didSwitch)
            let allLoadedAfterRootlessSwitch = await store.rootRefs()
            XCTAssertTrue(allLoadedAfterRootlessSwitch.contains { $0.id == priorRoot.id })

            let rootlessSnapshot = try await manager.awaitWorkspaceRootCatalogSnapshot(
                workspaceID: rootless.id,
                timeout: .seconds(1)
            )
            XCTAssertTrue(rootlessSnapshot.isGenuinelyRootless)
            XCTAssertEqual(rootlessSnapshot.configuredRootPaths, [])
            XCTAssertEqual(rootlessSnapshot.primaryRoots, [])

            let rootlessTree = await store.makeCurrentSnapshotFileTreePresentation(
                selection: StoredSelection(),
                request: WorkspaceFileTreePresentationRequest(
                    mode: .full,
                    filePathDisplay: .relative,
                    onlyIncludeRootsWithSelectedFiles: false,
                    includeLegend: false,
                    showCodeMapMarkers: false,
                    rootScope: .visibleWorkspace
                ),
                lookupContext: .visibleWorkspace,
                profile: .mcpRead
            )
            XCTAssertFalse(rootlessTree.content.contains("PriorDetached.txt"))
            XCTAssertFalse(rootlessTree.content.contains("TargetVisible.txt"))

            let rootlessSearchCatalog = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace)
            XCTAssertTrue(rootlessSearchCatalog.files.isEmpty)
            do {
                _ = try await StoreBackedWorkspaceSearch.search(
                    pattern: "*.txt",
                    mode: .path,
                    isRegex: false,
                    caseInsensitive: true,
                    maxPaths: 20,
                    paths: [],
                    rootScope: .visibleWorkspace,
                    store: store,
                    workspaceManager: manager
                )
                XCTFail("Rootless visible search must reject instead of searching a detached retained root")
            } catch let error as FileManagerError {
                guard case let .fileSystemServiceNotFoundWithContext(message) = error else {
                    return XCTFail("Expected no-workspace FileManagerError, got \(error)")
                }
                XCTAssertTrue(message.contains("No workspace is currently loaded in this window"))
            }

            let detachedReadOnRootless = try await reader.resolveReadFileRequest("PriorDetached.txt", rootScope: .visibleWorkspace)
            if case .workspace = detachedReadOnRootless {
                XCTFail("Detached retained root file must not resolve in a rootless visible workspace")
            }
        }

        @MainActor
        func testSupersededWorkspaceHydrationPreservesRetainedRootLifetime() async throws {
            let retainedRootURL = try makeTemporaryRoot(name: "SupersededRetainedRoot")
            let unretainedRootURL = try makeTemporaryRoot(name: "SupersededUnretainedRoot")
            let unretainedCanonicalPath = unretainedRootURL.standardizedFileURL.path
            let seedWorkspace = WorkspaceModel(name: "Seed", repoPaths: [retainedRootURL.path])
            let workspaceA = WorkspaceModel(
                name: "WorkspaceA",
                repoPaths: [retainedRootURL.path, unretainedRootURL.path]
            )
            let workspaceB = WorkspaceModel(name: "WorkspaceB", repoPaths: [])
            let manager = makeManager(workspaces: [seedWorkspace, workspaceA, workspaceB], active: workspaceB)
            let store = manager.fileManager.workspaceFileContextStore

            let initialSwitch = await manager.switchWorkspace(to: seedWorkspace, saveState: false, reason: "initial-seed")
            XCTAssertTrue(initialSwitch.didSwitch)
            let initialVisibleRoots = await store.rootRefs(scope: .visibleWorkspace)
            let retainedRoot = try XCTUnwrap(initialVisibleRoots.first)
            let retention = try await store.retainRoots(ids: [retainedRoot.id])
            addTeardownBlock { await store.releaseRootRetention(retention) }

            let returnToB = await manager.switchWorkspace(to: workspaceB, saveState: false, reason: "park-on-b")
            XCTAssertTrue(returnToB.didSwitch)

            let gate = RootHydrationSuspensionGate()
            let holdFlag = HydrationFirstCallGateFlag()
            await store.setRootLoadWillReturnHandlerForTesting { path, _ in
                guard path == unretainedCanonicalPath, holdFlag.claimFirst() else { return }
                await gate.hold()
            }
            addTeardownBlock {
                await store.setRootLoadWillReturnHandlerForTesting(nil)
                await gate.release()
            }

            let hydrateATask = Task { @MainActor in
                await manager.hydrateWorkspaceFoldersForTesting(for: workspaceA)
            }
            await gate.waitUntilHeld()

            let switchToBResult = await manager.switchWorkspace(to: workspaceB, saveState: false, reason: "supersede-with-b")
            XCTAssertTrue(switchToBResult.didSwitch)
            await gate.release()
            await hydrateATask.value

            let stillCurrent = await store.isRootRetentionCurrent(retention)
            XCTAssertTrue(stillCurrent, "Superseded hydration cleanup must preserve RootRetention lifetimes")
            let storedRoots = await store.roots()
            XCTAssertTrue(storedRoots.contains { $0.id == retainedRoot.id })
            XCTAssertFalse(storedRoots.contains { $0.standardizedFullPath == unretainedCanonicalPath })
        }

        @MainActor
        func testSupersededWorkspaceHydrationNeverDetachesSharedRootOwnedByNewlyActiveWorkspace() async throws {
            let sharedRootURL = try makeTemporaryRoot(name: "SharedRootOwnership")
            let sharedCanonicalPath = sharedRootURL.standardizedFileURL.path
            try "shared\n".write(
                to: sharedRootURL.appendingPathComponent("Shared.txt"),
                atomically: true,
                encoding: .utf8
            )
            let workspaceA = WorkspaceModel(name: "WorkspaceA", repoPaths: [sharedRootURL.path])
            let workspaceB = WorkspaceModel(name: "WorkspaceB", repoPaths: [sharedRootURL.path])
            let rootless = WorkspaceModel(name: "Rootless", repoPaths: [])
            let manager = makeManager(workspaces: [workspaceA, workspaceB, rootless], active: rootless)
            let store = manager.fileManager.workspaceFileContextStore

            let gate = RootHydrationSuspensionGate()
            let holdFlag = HydrationFirstCallGateFlag()
            let capturedRootID = HydrationRootIDBox()
            await store.setRootLoadWillReturnHandlerForTesting { path, rootID in
                guard path == sharedCanonicalPath, holdFlag.claimFirst() else { return }
                capturedRootID.set(rootID)
                await gate.hold()
            }
            addTeardownBlock {
                await store.setRootLoadWillReturnHandlerForTesting(nil)
                await gate.release()
            }

            let hydrateATask = Task { @MainActor in
                await manager.hydrateWorkspaceFoldersForTesting(for: workspaceA)
            }
            await gate.waitUntilHeld()

            let sharedRootID = try XCTUnwrap(capturedRootID.get())

            let waitingToAttach = RootHydrationSuspensionGate()
            manager.workspaceRootHydrationDidReceiveRootForTesting = { workspaceID, rootID in
                guard workspaceID == workspaceB.id, rootID == sharedRootID else { return }
                await waitingToAttach.hold()
            }
            addTeardownBlock { await waitingToAttach.release() }

            // B has received the shared root but has not yet attached its shell when A cancels.
            let switchToB = Task { @MainActor in
                await manager.switchWorkspace(to: workspaceB, saveState: false, reason: "shared-b")
            }
            await waitingToAttach.waitUntilHeld()
            XCTAssertFalse(manager.fileManager.ownsActiveVisibleRootShell(rootID: sharedRootID))

            await gate.release()
            await hydrateATask.value
            let rootsBeforeAttachment = await store.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(rootsBeforeAttachment.map(\.id), [sharedRootID])

            await waitingToAttach.release()
            let switchToBResult = await switchToB.value
            XCTAssertTrue(switchToBResult.didSwitch)
            XCTAssertEqual(manager.activeWorkspaceID, workspaceB.id)
            XCTAssertTrue(
                manager.fileManager.ownsActiveVisibleRootShell(rootID: sharedRootID),
                "Superseded Workspace A hydration must never detach a shared root owned by active Workspace B"
            )
            let visibleAfterRelease = await store.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(visibleAfterRelease.map(\.id), [sharedRootID])
            let snapshotB = try await manager.awaitWorkspaceRootCatalogSnapshot(
                workspaceID: workspaceB.id,
                timeout: .seconds(1)
            )
            XCTAssertEqual(snapshotB.primaryRoots.map(\.id), [sharedRootID])
            await store.unloadRoot(id: sharedRootID)
        }

        @MainActor
        func testDetachedRetainedCollidingRootDoesNotLeakIntoVisibleDisplayPathsOrPromptExport() async throws {
            let containerA = try makeTemporaryRoot(name: "DetachedContainerA")
            let containerB = try makeTemporaryRoot(name: "VisibleContainerB")
            let detachedRootURL = containerA.appendingPathComponent("Project", isDirectory: true)
            let visibleRootURL = containerB.appendingPathComponent("Project", isDirectory: true)
            try FileManager.default.createDirectory(at: detachedRootURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: visibleRootURL, withIntermediateDirectories: true)
            let visibleFileURL = visibleRootURL.appendingPathComponent("VisibleFile.txt")
            try Data("visible".utf8).write(to: visibleFileURL)

            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let workspaceA = WorkspaceModel(name: "WorkspaceA", repoPaths: [detachedRootURL.path])
            let workspaceB = WorkspaceModel(name: "WorkspaceB", repoPaths: [visibleRootURL.path])

            let filesVM = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let apiSettings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let settingsManager = WindowSettingsManager(windowID: -1)
            let promptVM = PromptViewModel(
                fileManager: filesVM,
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                apiSettingsViewModel: apiSettings,
                windowID: -1,
                settingsManager: settingsManager
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: filesVM,
                promptViewModel: promptVM,
                performInitialWorkspaceActivation: false
            )
            manager.workspaces = [source, workspaceA, workspaceB]
            manager.activeWorkspace = source

            let initialSwitch = await manager.switchWorkspace(to: workspaceA, saveState: false, reason: "load-detached-a")
            XCTAssertTrue(initialSwitch.didSwitch)

            let store = filesVM.workspaceFileContextStore
            let initialVisibleRoots = await store.rootRefs(scope: .visibleWorkspace)
            let loadedA = try XCTUnwrap(initialVisibleRoots.first)
            let retention = try await store.retainRoots(ids: [loadedA.id])
            addTeardownBlock { await store.releaseRootRetention(retention) }

            let switchToB = await manager.switchWorkspace(to: workspaceB, saveState: false, reason: "switch-to-visible-b")
            XCTAssertTrue(switchToB.didSwitch)

            // Wait for Workspace B's file record to be indexed under the visible root.
            let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(visibleRoots.map(\.standardizedFullPath), [visibleRootURL.standardizedFileURL.path])
            let allRoots = await store.rootRefs(scope: .allLoaded)
            XCTAssertEqual(allRoots.count, 2)

            let service = MCPService(
                hostBootstrapOperation: {},
                controllerStartOperation: {},
                controllerFullShutdownOperation: {}
            )
            let oracle = OracleViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                promptViewModel: promptVM,
                workspaceManager: manager,
                chatData: ChatDataService()
            )
            let mcpServer = MCPServerViewModel(
                service: service,
                promptVM: promptVM,
                oracleVM: oracle,
                workspaceManager: manager,
                windowID: -1,
                workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("unused")
                },
                ensureGitDataRootLoaded: { _, _ in
                    throw MCPError.internalError("unused")
                }
            )

            let reader = WorkspaceReadableFileService(store: store)
            let visibleResolution = try await reader.resolveReadFileRequest("VisibleFile.txt", rootScope: .visibleWorkspace)
            guard case let .workspace(visibleMatch) = visibleResolution else {
                return XCTFail("Expected visible file-read resolution for VisibleFile.txt, got \(visibleResolution)")
            }
            let displayPath = await mcpServer.prefixedRelativePath(for: visibleMatch.file, rootScope: .visibleWorkspace)
            XCTAssertEqual(displayPath, "VisibleFile.txt")

            let blockedExportURL = detachedRootURL.appendingPathComponent("detached-export.md")
            do {
                _ = try await mcpServer.writePromptExportFile(
                    path: blockedExportURL.path,
                    content: "blocked",
                    lookupRootScope: .visibleWorkspace,
                    mutationRootMappings: []
                )
                XCTFail("Visible prompt export must reject paths under an unrelated detached retained root")
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, "Protected prompt export outside a loaded workspace root is unsupported.")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: blockedExportURL.path))

            let allowedExportURL = visibleRootURL.appendingPathComponent("visible-export.md")
            let writtenPath = try await mcpServer.writePromptExportFile(
                path: allowedExportURL.path,
                content: "exported",
                lookupRootScope: .visibleWorkspace,
                mutationRootMappings: []
            )
            XCTAssertEqual(writtenPath.absolutePath, allowedExportURL.standardizedFileURL.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: allowedExportURL.path))
            let refreshedVisibleRoots = await store.rootRefs(scope: .visibleWorkspace)
            XCTAssertEqual(
                MCPWindowWorkspaceToolHelpers.prefixedRelativePath(
                    forPath: writtenPath.absolutePath,
                    rootRefs: refreshedVisibleRoots
                ),
                "visible-export.md"
            )

            // Valid non-.visibleWorkspace session-bound scope export succeeds when paired with matching physical mappings.
            let visibleRootRef = try XCTUnwrap(refreshedVisibleRoots.first)
            let visibleCanonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(visibleRootRef.fullPath))
            let sessionExportURL = visibleRootURL.appendingPathComponent("session-scoped-export.md")
            let sessionScope: WorkspaceLookupRootScope = .validatedSessionBoundWorkspace(
                canonicalRoots: [visibleRootRef],
                physicalRoots: []
            )
            let sessionMappings = [
                DomainMutationPhysicalRootMapping(
                    canonicalRoot: visibleCanonicalPath,
                    physicalRoot: visibleCanonicalPath
                )
            ]
            let sessionWrittenPath = try await mcpServer.writePromptExportFile(
                path: sessionExportURL.path,
                content: "session-exported",
                lookupRootScope: sessionScope,
                mutationRootMappings: sessionMappings
            )
            XCTAssertEqual(sessionWrittenPath.absolutePath, sessionExportURL.standardizedFileURL.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: sessionExportURL.path))
        }

        @MainActor
        func testBuildTabClipboardContentPropagatesCancellationError() async throws {
            let rootURL = try makeTemporaryRoot(name: "ClipboardCancel")
            let workspace = WorkspaceModel(
                name: "Clipboard Cancel",
                repoPaths: [rootURL.path],
                composeTabs: [ComposeTabState(id: UUID(), name: "Tab")],
                activeComposeTabID: nil
            )
            let manager = makeManager(workspaces: [workspace], active: workspace)
            let promptVM = manager.promptViewModel
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let service = MCPService(
                hostBootstrapOperation: {},
                controllerStartOperation: {},
                controllerFullShutdownOperation: {}
            )
            let oracle = OracleViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                promptViewModel: promptVM,
                workspaceManager: manager,
                chatData: ChatDataService()
            )
            let mcpServer = MCPServerViewModel(
                service: service,
                promptVM: promptVM,
                oracleVM: oracle,
                workspaceManager: manager,
                windowID: -1,
                workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("unused")
                },
                ensureGitDataRootLoaded: { _, _ in
                    throw MCPError.internalError("unused")
                }
            )
            let cancelledTask = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                let cfg = PromptContextResolved(
                    includeFiles: false,
                    includeUserPrompt: true,
                    includeMetaPrompts: false,
                    includeFileTree: false,
                    fileTreeMode: .none,
                    codeMapUsage: .none,
                    gitInclusion: .none,
                    storedPromptIds: nil
                )
                let snapshot = MCPTabContextSnapshot(
                    tabID: workspace.composeTabs.first?.id ?? UUID(),
                    windowID: -1,
                    workspaceID: workspace.id,
                    promptText: "Export",
                    selection: StoredSelection(),
                    selectedMetaPromptIDs: [],
                    tabName: "Tab",
                    runID: nil,
                    activeAgentSessionID: nil,
                    explicitlyBound: true
                )
                return try await mcpServer.buildTabClipboardContent(cfg: cfg, context: snapshot)
            }
            do {
                _ = try await cancelledTask.value
                XCTFail("Expected cancelled buildTabClipboardContent to throw CancellationError")
            } catch is CancellationError {}
        }

        @MainActor
        func testInactiveContextBuilderProjectionNormalizesWhitespaceEmptyEntriesAndSystemWorkspaces() async throws {
            let rootURL = try makeTemporaryRoot(name: "InactiveContextBuilder")
            let visibleRootURL = try makeTemporaryRoot(name: "ActiveContextBuilder")
            let fileURL = rootURL.appendingPathComponent("File.txt")
            let visibleFileURL = visibleRootURL.appendingPathComponent("Other.txt")
            try "inactive\n".write(to: fileURL, atomically: true, encoding: .utf8)
            try "active\n".write(to: visibleFileURL, atomically: true, encoding: .utf8)

            let source = WorkspaceModel(name: "Source", repoPaths: [])
            let inactiveTabID = UUID()
            let loadedInactive = WorkspaceModel(
                name: "Inactive Loaded",
                repoPaths: [rootURL.path],
                composeTabs: [ComposeTabState(id: inactiveTabID, name: "Inactive")],
                activeComposeTabID: inactiveTabID
            )
            let activeTabID = UUID()
            let active = WorkspaceModel(
                name: "Active",
                repoPaths: [visibleRootURL.path],
                composeTabs: [ComposeTabState(id: activeTabID, name: "Active")],
                activeComposeTabID: activeTabID
            )
            let manager = makeManager(workspaces: [source, loadedInactive, active], active: source)
            let store = manager.promptViewModel.workspaceFileContextStore

            let switchToInactive = await manager.switchWorkspace(to: loadedInactive, saveState: false, reason: "load-a")
            XCTAssertTrue(switchToInactive.didSwitch)
            let initialRoots = await store.rootRefs(scope: .visibleWorkspace)
            let retainedRoot = try XCTUnwrap(initialRoots.first)
            let retention = try await store.retainRoots(ids: [retainedRoot.id])
            addTeardownBlock { await store.releaseRootRetention(retention) }

            let switchToActive = await manager.switchWorkspace(to: active, saveState: false, reason: "switch-b")
            XCTAssertTrue(switchToActive.didSwitch)

            let allRoots = await store.rootRefs(scope: .allLoaded)
            let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(rootURL.path))
            let lookupContext = WorkspaceLookupContext(
                rootScope: .sessionBoundWorkspace(canonicalRootPaths: [canonicalPath], physicalRootPaths: []),
                bindingProjection: nil
            )
            var inactive = loadedInactive
            inactive.repoPaths = ["   ", "  \(rootURL.path)  ", "file:///ignored/root", rootURL.path]
            try MCPPhysicalContextBuilderToolService.validateInactiveWorkspaceProjection(
                workspace: inactive,
                scopedRoots: allRoots,
                lookupContext: lookupContext
            )

            var unloadedWorkspace = inactive
            let missingURL = try makeTemporaryRoot(name: "MissingContextBuilderRoot")
            unloadedWorkspace.repoPaths = ["  \(missingURL.path)  "]
            do {
                try MCPPhysicalContextBuilderToolService.validateInactiveWorkspaceProjection(
                    workspace: unloadedWorkspace,
                    scopedRoots: allRoots,
                    lookupContext: lookupContext
                )
                XCTFail("Expected unloaded inactive workspace root to fail validation")
            } catch let MCPError.invalidParams(message) {
                XCTAssertTrue(message?.contains("projection is unavailable") == true)
            }

            var systemWorkspace = inactive
            systemWorkspace.isSystemWorkspace = true
            do {
                try MCPPhysicalContextBuilderToolService.validateInactiveWorkspaceProjection(
                    workspace: systemWorkspace,
                    scopedRoots: allRoots,
                    lookupContext: lookupContext
                )
                XCTFail("Expected system workspace to fail inactive Context Builder projection validation")
            } catch let MCPError.invalidParams(message) {
                XCTAssertTrue(message?.contains("projection is unavailable") == true)
            }
        }

        @MainActor
        private func makeManager(
            workspaces: [WorkspaceModel],
            active: WorkspaceModel
        ) -> WorkspaceManagerViewModel {
            let files = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let apiSettings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: files,
                apiSettingsViewModel: apiSettings,
                windowID: -1,
                settingsManager: WindowSettingsManager(windowID: -1)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: files,
                promptViewModel: prompt,
                performInitialWorkspaceActivation: false
            )
            manager.workspaces = workspaces
            manager.activeWorkspace = active
            return manager
        }

        private func makeTemporaryRoot(name: String) throws -> URL {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            return root
        }
    }

    private actor RootHydrationSuspensionGate {
        private var held = false
        private var released = false
        private var heldWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            held = true
            let waiters = heldWaiters
            heldWaiters.removeAll()
            waiters.forEach { $0.resume() }
            guard !released else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func waitUntilHeld() async {
            guard !held else { return }
            await withCheckedContinuation { heldWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private final class HydrationFirstCallGateFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claimFirst() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    private final class HydrationRootIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var rootID: UUID?

        func set(_ id: UUID) {
            lock.lock()
            rootID = id
            lock.unlock()
        }

        func get() -> UUID? {
            lock.lock()
            defer { lock.unlock() }
            return rootID
        }
    }
#endif
