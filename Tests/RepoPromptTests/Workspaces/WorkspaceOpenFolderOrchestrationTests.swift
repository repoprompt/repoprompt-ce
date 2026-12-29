import Foundation
@testable import RepoPromptApp
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

#if DEBUG
    @MainActor
    final class WorkspaceOpenFolderOrchestrationTests: XCTestCase {
        private var originalMCPAutoStart = false
        private var originalStoragePath: String?
        private var storageRoot: URL!
        private var managers: [WorkspaceManagerViewModel] = []
        private var domainBridges: [DomainWorkspacePresentationBridge] = []
        private var domainRuntimes: [MCPDomainRuntime] = []

        override func setUp() async throws {
            try await super.setUp()
            originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            originalStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("WorkspaceOpenFolderOrchestrationTests-\(UUID().uuidString)", isDirectory: true)
            storageRoot = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: storageRoot)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            UserDefaults.standard.set(storageRoot.path, forKey: "GlobalCustomStorageURL")
            await ChatDataService.test_setWorkspaceRootOverride(storageRoot)
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
        }

        override func tearDown() async throws {
            domainBridges.forEach { $0.stop() }
            domainBridges.removeAll()
            managers.forEach { $0.prepareForWindowClose() }
            managers.removeAll()
            for runtime in domainRuntimes {
                await runtime.workspaceStore.testSetAfterExactRootSavedMarkerRead(nil)
                _ = await runtime.shutdown()
            }
            domainRuntimes.removeAll()
            await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
            await ChatDataService.test_setWorkspaceRootOverride(nil)
            try? FileManager.default.removeItem(at: storageRoot)
            if let originalStoragePath {
                UserDefaults.standard.set(originalStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
            try await super.tearDown()
        }

        func testNoMatchCreatesAndActivatesPersistentWorkspace() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "NewProject")
            let countBeforeOpen = manager.workspaces.count

            try await manager.openWorkspace(
                fromFolderURL: folder,
                behavior: .createNewWorkspace
            )

            let activeWorkspace = try XCTUnwrap(manager.activeWorkspace)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen + 1)
            XCTAssertEqual(activeWorkspace.repoPaths, [folder.path])
            XCTAssertFalse(activeWorkspace.isEphemeral)
            XCTAssertEqual(activeWorkspace.isSavedWorkspace, true)
        }

        func testConcurrentNoMatchOpensShareOneAuthoritativeWorkspace() async throws {
            let runtime = try await makeDomainRuntime()
            let firstManager = makeManager(domainRuntime: runtime)
            let secondManager = makeManager(domainRuntime: runtime)
            await firstManager.awaitInitialized()
            await secondManager.awaitInitialized()
            let folder = try makeFolder(named: "ConcurrentProject")
            let barrier = TwoPartyAsyncBarrier()
            firstManager.setPersistentFolderOpenDidSnapshotHandlerForTesting {
                await barrier.arriveAndWait()
            }
            secondManager.setPersistentFolderOpenDidSnapshotHandlerForTesting {
                await barrier.arriveAndWait()
            }

            async let firstOpen: Void = firstManager.openWorkspace(
                fromFolderURL: folder,
                behavior: .createNewWorkspace
            )
            async let secondOpen: Void = secondManager.openWorkspace(
                fromFolderURL: folder,
                behavior: .createNewWorkspace
            )
            _ = try await (firstOpen, secondOpen)

            let snapshot = await firstManager.workspaceRoutingCatalogSnapshot()
            let routingSnapshot = try XCTUnwrap(snapshot)
            let matches = routingSnapshot.filter {
                WorkspaceFolderOpenResolver.containsExactRoot(folder.path, in: $0)
            }
            XCTAssertEqual(matches.count, 1)
            XCTAssertEqual(matches.first?.isSavedWorkspace, true)
            XCTAssertEqual(firstManager.activeWorkspaceID, matches.first?.id)
            XCTAssertEqual(secondManager.activeWorkspaceID, matches.first?.id)
            XCTAssertEqual(
                firstManager.workspaces.count(where: {
                    WorkspaceFolderOpenResolver.containsExactRoot(folder.path, in: $0)
                }),
                1
            )
            XCTAssertEqual(
                secondManager.workspaces.count(where: {
                    WorkspaceFolderOpenResolver.containsExactRoot(folder.path, in: $0)
                }),
                1
            )
        }

        func testInteractiveOpenUsesCurrentAuthorityRecentOrderingAfterSnapshot() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1301)
            let requestedFolder = try makeFolder(named: "CurrentAuthorityOrdering")
            let secondaryFolder = try makeFolder(named: "CurrentAuthorityOrderingSecondary")
            let older = try WorkspaceModel(
                id: workspaceID(10),
                dateModified: Date(timeIntervalSinceReferenceDate: 900),
                name: "Older",
                repoPaths: [requestedFolder.path],
                lastUsed: Date(timeIntervalSinceReferenceDate: 100)
            )
            try await createAuthorityWorkspace(older, using: client)

            let openingManager = makeManager(domainRuntime: runtime)
            await openingManager.awaitInitialized()

            let commonDate = Date(timeIntervalSinceReferenceDate: 200)
            let hidden = try WorkspaceModel(
                id: workspaceID(7),
                dateModified: Date(timeIntervalSinceReferenceDate: 400),
                name: "Hidden",
                repoPaths: [requestedFolder.path],
                lastUsed: Date(timeIntervalSinceReferenceDate: 400),
                isHiddenInMenus: true
            )
            let system = try WorkspaceModel(
                id: workspaceID(6),
                dateModified: Date(timeIntervalSinceReferenceDate: 300),
                name: "System",
                repoPaths: [requestedFolder.path],
                lastUsed: Date(timeIntervalSinceReferenceDate: 300),
                isSystemWorkspace: true
            )
            let beta = try WorkspaceModel(
                id: workspaceID(5),
                dateModified: commonDate,
                name: "beta",
                repoPaths: [requestedFolder.path],
                lastUsed: commonDate
            )
            let lowercaseAlphaLaterID = try WorkspaceModel(
                id: workspaceID(4),
                dateModified: commonDate,
                name: "alpha",
                repoPaths: [requestedFolder.path],
                lastUsed: commonDate
            )
            let uppercaseAlphaLaterID = try WorkspaceModel(
                id: workspaceID(2),
                dateModified: commonDate,
                name: "Alpha",
                repoPaths: [requestedFolder.path],
                lastUsed: commonDate
            )
            let expectedWinner = try WorkspaceModel(
                id: workspaceID(1),
                dateModified: commonDate,
                name: "Alpha",
                repoPaths: [secondaryFolder.path, requestedFolder.path],
                lastUsed: commonDate
            )
            let insertedAfterSnapshot = [
                hidden,
                system,
                beta,
                lowercaseAlphaLaterID,
                uppercaseAlphaLaterID,
                expectedWinner
            ]
            openingManager.setPersistentFolderOpenDidSnapshotHandlerForTesting {
                for workspace in insertedAfterSnapshot {
                    _ = try? await client.create(
                        workspace,
                        fileURL: self.authorityWorkspaceFileURL(workspace.id)
                    )
                }
            }

            try await openingManager.openWorkspace(
                fromFolderURL: requestedFolder,
                behavior: .createNewWorkspace
            )

            let catalogSnapshot = await openingManager.workspaceRoutingCatalogSnapshot()
            let snapshot = try XCTUnwrap(catalogSnapshot)
            let exactRootMatches = snapshot.filter {
                WorkspaceFolderOpenResolver.containsExactRoot(requestedFolder.path, in: $0)
            }
            XCTAssertEqual(
                Set(exactRootMatches.map(\.id)),
                Set(([older] + insertedAfterSnapshot).map(\.id)),
                "Folder-open reuse must not create a third workspace from the stale caller snapshot"
            )
            XCTAssertEqual(openingManager.activeWorkspaceID, expectedWinner.id)
            XCTAssertEqual(
                openingManager.workspacesForMenu(.init(includeTemporary: true)).first(where: {
                    WorkspaceFolderOpenResolver.containsExactRoot(requestedFolder.path, in: $0)
                })?.id,
                expectedWinner.id
            )
            let authoritySelection = try await client.exactRootSelection(
                canonicalRootPath: canonicalRootPath(requestedFolder)
            )
            guard case let .matched(authorityWinner) = authoritySelection else {
                return XCTFail("Expected the runtime read to select an existing workspace")
            }
            XCTAssertEqual(authorityWinner.document.workspaceID, expectedWinner.id)
            XCTAssertEqual(
                WorkspaceFolderOpenResolver.bestEligibleMatch(
                    forFolderPath: requestedFolder.path,
                    in: exactRootMatches
                )?.id,
                expectedWinner.id,
                "The runtime winner must match the complete Recent Workspaces ordering"
            )
        }

        func testAuthorityRecentOrderingPersistsAcrossRestart() async throws {
            let profileIdentifier = "workspace-open-folder-recent-ordering-\(UUID().uuidString)"
            let runtime = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1322)
            let folder = try makeFolder(named: "PersistedRecentOrdering")
            let recentlyModified = try WorkspaceModel(
                id: workspaceID(2),
                dateModified: Date(timeIntervalSinceReferenceDate: 20),
                name: "Recently Modified",
                repoPaths: [folder.path],
                lastUsed: Date(timeIntervalSinceReferenceDate: 10)
            )
            let expectedWinner = try WorkspaceModel(
                id: workspaceID(1),
                dateModified: Date(timeIntervalSinceReferenceDate: 10),
                name: "Recently Used",
                repoPaths: [folder.path],
                lastUsed: Date(timeIntervalSinceReferenceDate: 20)
            )
            try await createAuthorityWorkspace(recentlyModified, using: client)
            try await createAuthorityWorkspace(expectedWinner, using: client)
            let proposed = WorkspaceModel(name: "Must Not Create", repoPaths: [folder.path])

            let resolution = try await client.resolveOrCreatePersistentWorkspace(
                proposed,
                fileURL: authorityWorkspaceFileURL(proposed.id),
                canonicalRootPath: canonicalRootPath(folder)
            )
            XCTAssertEqual(resolution.exactRootResolution, .reused)
            XCTAssertEqual(resolution.workspace?.document.workspaceID, expectedWinner.id)

            _ = await runtime.shutdown()
            domainRuntimes.removeAll { $0 === runtime }
            let restarted = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let restartedClient = DomainWorkspaceAuthorityClient(store: restarted.workspaceStore, windowID: -1323)
            let selection = try await restartedClient.exactRootSelection(canonicalRootPath: canonicalRootPath(folder))
            guard case let .matched(selected) = selection else {
                return XCTFail("Expected persisted exact-root selection after restart")
            }
            XCTAssertEqual(selected.document.workspaceID, expectedWinner.id)
        }

        func testConcurrentRootAdditionIsReusedInsteadOfCreatingDuplicateWorkspace() async throws {
            let runtime = try await makeDomainRuntime()
            let openingManager = makeManager(domainRuntime: runtime)
            let mutatingManager = makeManager(domainRuntime: runtime)
            await openingManager.awaitInitialized()
            await mutatingManager.awaitInitialized()
            let existingFolder = try makeFolder(named: "ExistingBeforeRootAddition")
            let requestedFolder = try makeFolder(named: "AddedDuringFolderOpen")
            let creation = try mutatingManager.createPersistentWorkspace(
                name: "Existing Root Receiver",
                repoPaths: [existingFolder.path]
            )
            // Finish setup through its retained receipt before starting the root-edit race.
            let existing = try await creation.publishedWorkspace()
            let mutationGate = WorkspaceRootMutationTestGate()
            let folderOpenSnapshotBarrier = TwoPartyAsyncBarrier()
            openingManager.setPersistentFolderOpenDidSnapshotHandlerForTesting {
                await folderOpenSnapshotBarrier.arriveAndWait()
            }
            await runtime.workspaceStore.testSetAfterWorkspaceMutationGateAcquired { workspaceID in
                guard workspaceID == existing.id else { return }
                await mutationGate.pauseUntilReleased()
            }
            defer {
                openingManager.setPersistentFolderOpenDidSnapshotHandlerForTesting(nil)
                Task {
                    await runtime.workspaceStore.testSetAfterWorkspaceMutationGateAcquired(nil)
                }
            }

            async let rootAddition: Void = mutatingManager.addFolder(requestedFolder, to: existing)
            await mutationGate.waitUntilPaused()
            async let folderOpen: Void = openingManager.openWorkspace(
                fromFolderURL: requestedFolder,
                behavior: .createNewWorkspace
            )
            // The caller must capture a catalog without the new root while its mutation is gated.
            await folderOpenSnapshotBarrier.arriveAndWait()
            await mutationGate.release()
            _ = try await (rootAddition, folderOpen)

            let catalogSnapshot = await openingManager.workspaceRoutingCatalogSnapshot()
            let snapshot = try XCTUnwrap(catalogSnapshot)
            let matches = snapshot.filter {
                WorkspaceFolderOpenResolver.containsExactRoot(requestedFolder.path, in: $0)
            }
            XCTAssertEqual(matches.map(\.id), [existing.id])
            XCTAssertEqual(openingManager.activeWorkspaceID, existing.id)
        }

        func testResolveOrCreateExcludesVisibleRetiredWorkspaceAndReplaysCreatedProvenance() async throws {
            let profileIdentifier = "workspace-open-folder-created-provenance-\(UUID().uuidString)"
            let runtime = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1310)
            let folder = try makeFolder(named: "VisibleRetiredExactRoot")
            let retired = try WorkspaceModel(
                id: workspaceID(20),
                dateModified: Date(timeIntervalSinceReferenceDate: 200),
                name: "Visible Retired",
                repoPaths: [folder.path],
                consolidatedIntoWorkspaceID: workspaceID(999)
            )
            try await createAuthorityWorkspace(retired, using: client)
            let proposed = try WorkspaceModel(
                id: workspaceID(21),
                dateModified: Date(timeIntervalSinceReferenceDate: 100),
                name: "Replacement",
                repoPaths: [folder.path]
            )
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath(folder),
                operationID: UUID(),
                windowID: -1310
            )

            let first = await runtime.workspaceStore.execute(envelope)
            let replay = await runtime.workspaceStore.execute(envelope)
            let snapshot = await runtime.workspaceStore.snapshot()

            XCTAssertEqual(first.disposition, .applied)
            XCTAssertEqual(first.exactRootResolution, .created)
            XCTAssertEqual(first.workspace?.document.workspaceID, proposed.id)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.exactRootResolution, .created)
            XCTAssertEqual(replay.workspace?.document.workspaceID, proposed.id)
            XCTAssertTrue(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == retired.id
            }))
            XCTAssertTrue(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == proposed.id
            }))

            _ = await runtime.shutdown()
            domainRuntimes.removeAll { $0 === runtime }
            let restarted = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let replayAfterRestart = await restarted.workspaceStore.execute(envelope)

            XCTAssertEqual(replayAfterRestart.disposition, .deduplicated)
            XCTAssertEqual(replayAfterRestart.exactRootResolution, .created)
            XCTAssertEqual(replayAfterRestart.workspace?.document.workspaceID, proposed.id)
        }

        func testResolveOrCreateRejectsRetiredWorkspaceIDCollision() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1321)
            let folder = try makeFolder(named: "RetiredExactRootIDCollision")
            let retired = try WorkspaceModel(
                id: workspaceID(22),
                name: "Retired Collision",
                repoPaths: [folder.path],
                consolidatedIntoWorkspaceID: workspaceID(999)
            )
            try await createAuthorityWorkspace(retired, using: client)
            let envelope = try resolveOrCreateEnvelope(
                retired,
                canonicalRootPath: canonicalRootPath(folder),
                operationID: UUID(),
                windowID: -1321
            )

            let first = await runtime.workspaceStore.execute(envelope)
            let replay = await runtime.workspaceStore.execute(envelope)
            let snapshot = await runtime.workspaceStore.snapshot()

            XCTAssertEqual(first.disposition, .conflict)
            XCTAssertEqual(first.errorCode, .stateConflict)
            XCTAssertEqual(first.diagnostic, "exact_root_workspace_id_collision")
            XCTAssertNil(first.exactRootResolution)
            XCTAssertEqual(first.workspace?.document.workspaceID, retired.id)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.errorCode, .stateConflict)
            XCTAssertEqual(replay.diagnostic, "exact_root_workspace_id_collision")
            XCTAssertNil(replay.exactRootResolution)
            XCTAssertEqual(snapshot.workspaces.count(where: {
                $0.document.workspaceID == retired.id
            }), 1)
        }

        func testResolveOrCreateBlocksIncompleteWorkingOnlyRestoreAndReplaysRecoveryProvenance() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1311)
            let folder = try makeFolder(named: "IncompleteWorkingOnlyRestore")
            let retired = try WorkspaceModel(
                id: workspaceID(30),
                dateModified: Date(timeIntervalSinceReferenceDate: 200),
                name: "Incomplete Restore",
                repoPaths: [folder.path],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: workspaceID(999)
            )
            try await createAuthorityWorkspace(retired, using: client)
            let retiredAuthoritySnapshot = await client.workspaceSnapshot(retired.id)
            let retiredSnapshot = try XCTUnwrap(retiredAuthoritySnapshot)
            var restoredWorking = retired
            restoredWorking.isHiddenInMenus = false
            restoredWorking.consolidatedIntoWorkspaceID = nil
            let working = try await client.replaceWorking(
                restoredWorking,
                fileURL: retiredSnapshot.document.fileURL,
                expectedWorkspaceRevision: retiredSnapshot.revisions.workingRevision
            )
            XCTAssertEqual(working.disposition, .applied)
            XCTAssertNotNil(working.after?.dirtyRevision)

            let proposed = try WorkspaceModel(
                id: workspaceID(31),
                name: "Must Not Be Created",
                repoPaths: [folder.path]
            )
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath(folder),
                operationID: UUID(),
                windowID: -1311
            )
            let selection = try await client.exactRootSelection(canonicalRootPath: canonicalRootPath(folder))
            XCTAssertEqual(selection, .recoveryBlocked)

            let first = await runtime.workspaceStore.execute(envelope)
            let replay = await runtime.workspaceStore.execute(envelope)
            let snapshot = await runtime.workspaceStore.snapshot()

            XCTAssertEqual(first.disposition, .conflict)
            XCTAssertEqual(first.errorCode, .stateConflict)
            XCTAssertEqual(first.diagnostic, "exact_root_restoration_incomplete")
            XCTAssertEqual(first.exactRootResolution, .recoveryBlocked)
            XCTAssertNil(first.workspace)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.errorCode, .stateConflict)
            XCTAssertEqual(replay.diagnostic, "exact_root_restoration_incomplete")
            XCTAssertEqual(replay.exactRootResolution, .recoveryBlocked)
            XCTAssertNil(replay.workspace)
            XCTAssertFalse(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == proposed.id
            }))
        }

        func testResolveOrCreateBlocksDirtyMatchWhenSavedDocumentIsUnreadable() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1313)
            let folder = try makeFolder(named: "UnreadableSavedExactRoot")
            let existing = try WorkspaceModel(
                id: workspaceID(35),
                name: "Unreadable Saved Match",
                repoPaths: [folder.path]
            )
            try await createAuthorityWorkspace(existing, using: client)
            let authoritySnapshot = await client.workspaceSnapshot(existing.id)
            let existingSnapshot = try XCTUnwrap(authoritySnapshot)
            var dirtyWorking = existing
            dirtyWorking.name = "Unreadable Saved Match Updated"
            let dirtyOutcome = try await client.replaceWorking(
                dirtyWorking,
                fileURL: existingSnapshot.document.fileURL,
                expectedWorkspaceRevision: existingSnapshot.revisions.workingRevision
            )
            XCTAssertEqual(dirtyOutcome.disposition, .applied)
            XCTAssertNotNil(dirtyOutcome.after?.dirtyRevision)
            try FileManager.default.removeItem(at: existingSnapshot.document.fileURL)

            let proposed = try WorkspaceModel(
                id: workspaceID(36),
                name: "Must Not Be Created",
                repoPaths: [folder.path]
            )
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath(folder),
                operationID: UUID(),
                windowID: -1313
            )
            let selection = try await client.exactRootSelection(canonicalRootPath: canonicalRootPath(folder))
            XCTAssertEqual(selection, .recoveryBlocked)

            let first = await runtime.workspaceStore.execute(envelope)
            let replay = await runtime.workspaceStore.execute(envelope)
            let snapshot = await runtime.workspaceStore.snapshot()

            XCTAssertEqual(first.disposition, .conflict)
            XCTAssertEqual(first.errorCode, .stateConflict)
            XCTAssertEqual(first.diagnostic, "exact_root_restoration_incomplete")
            XCTAssertEqual(first.exactRootResolution, .recoveryBlocked)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.exactRootResolution, .recoveryBlocked)
            XCTAssertFalse(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == proposed.id
            }))
        }

        func testResolveOrCreatePrefersOrdinaryDirtyMatchOverNewerIncompleteRestore() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1312)
            let folder = try makeFolder(named: "DirtyAlternativeToIncompleteRestore")
            let retired = try WorkspaceModel(
                id: workspaceID(40),
                dateModified: Date(timeIntervalSinceReferenceDate: 300),
                name: "Newer Incomplete Restore",
                repoPaths: [folder.path],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: workspaceID(999)
            )
            try await createAuthorityWorkspace(retired, using: client)
            let retiredAuthoritySnapshot = await client.workspaceSnapshot(retired.id)
            let retiredSnapshot = try XCTUnwrap(retiredAuthoritySnapshot)
            var restoredWorking = retired
            restoredWorking.isHiddenInMenus = false
            restoredWorking.consolidatedIntoWorkspaceID = nil
            let restoredOutcome = try await client.replaceWorking(
                restoredWorking,
                fileURL: retiredSnapshot.document.fileURL,
                expectedWorkspaceRevision: retiredSnapshot.revisions.workingRevision
            )
            XCTAssertEqual(restoredOutcome.disposition, .applied)

            let ordinary = try WorkspaceModel(
                id: workspaceID(41),
                dateModified: Date(timeIntervalSinceReferenceDate: 100),
                name: "Ordinary Dirty Match",
                repoPaths: [folder.path]
            )
            try await createAuthorityWorkspace(ordinary, using: client)
            let ordinaryAuthoritySnapshot = await client.workspaceSnapshot(ordinary.id)
            let ordinarySnapshot = try XCTUnwrap(ordinaryAuthoritySnapshot)
            var dirtyOrdinary = ordinary
            dirtyOrdinary.name = "Ordinary Dirty Match Updated"
            dirtyOrdinary.dateModified = Date(timeIntervalSinceReferenceDate: 200)
            let dirtyOutcome = try await client.replaceWorking(
                dirtyOrdinary,
                fileURL: ordinarySnapshot.document.fileURL,
                expectedWorkspaceRevision: ordinarySnapshot.revisions.workingRevision
            )
            XCTAssertEqual(dirtyOutcome.disposition, .applied)
            XCTAssertNotNil(dirtyOutcome.after?.dirtyRevision)

            let proposed = try WorkspaceModel(
                id: workspaceID(42),
                name: "Must Not Be Created",
                repoPaths: [folder.path]
            )
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath(folder),
                operationID: UUID(),
                windowID: -1312
            )
            let selection = try await client.exactRootSelection(canonicalRootPath: canonicalRootPath(folder))
            guard case let .matched(selected) = selection else {
                return XCTFail("Expected the ordinary dirty workspace to remain eligible")
            }
            XCTAssertEqual(selected.document.workspaceID, ordinary.id)

            let first = await runtime.workspaceStore.execute(envelope)
            let replay = await runtime.workspaceStore.execute(envelope)
            let snapshot = await runtime.workspaceStore.snapshot()

            XCTAssertEqual(first.disposition, .unchanged)
            XCTAssertEqual(first.exactRootResolution, .reused)
            XCTAssertEqual(first.workspace?.document.workspaceID, ordinary.id)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.exactRootResolution, .reused)
            XCTAssertEqual(replay.workspace?.document.workspaceID, ordinary.id)
            XCTAssertFalse(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == proposed.id
            }))
        }

        func testExactRootSelectionNoMatchDoesNotCreateWorkspace() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "ReadOnlyNoMatch")
            let before = await runtime.workspaceStore.snapshot()
            let localCount = manager.workspaces.count

            let selection = try await manager.persistentFolderOpenSelection(forFolderPath: folder.path)

            guard case .noMatch = selection else { return XCTFail("Expected no match") }
            let after = await runtime.workspaceStore.snapshot()
            XCTAssertEqual(after, before)
            XCTAssertEqual(manager.workspaces.count, localCount)
        }

        func testExactRootReadAndResolutionDetectSaveDuringEligibilityInspection() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1314)
            let folder = try makeFolder(named: "EligibilitySaveInterleaving")
            let existing = WorkspaceModel(name: "Save interleaving", repoPaths: [folder.path])
            try await createAuthorityWorkspace(existing, using: client)
            let proposed = WorkspaceModel(name: "Must not create", repoPaths: [folder.path])
            let initial = await client.snapshot()
            for resolveCommand in [false, true] {
                let currentSnapshot = await client.canonicalWorkspaceSnapshot(existing.id)
                let current = try XCTUnwrap(currentSnapshot)
                var working = existing
                working.name = "Dirty \(resolveCommand)"
                let dirty = try await client.replaceWorking(
                    working,
                    fileURL: current.document.fileURL,
                    expectedWorkspaceRevision: current.revisions.workingRevision
                )
                XCTAssertEqual(dirty.disposition, .applied)
                let dirtySnapshot = try XCTUnwrap(dirty.workspace)
                // Save does not take the catalog gate. This is a real reentrant mutation, not
                // a synthetic revision bump: the saved eligibility baseline changes under the read.
                await runtime.workspaceStore.testSetAfterExactRootSavedMarkerRead { workspaceID in
                    guard workspaceID == existing.id else { return }
                    await runtime.workspaceStore.testSetAfterExactRootSavedMarkerRead(nil)
                    let saved = await runtime.workspaceStore.execute(.init(
                        operationID: UUID(),
                        expectedWorkspaceRevision: dirtySnapshot.revisions.workingRevision,
                        origin: .appPresentation(windowID: -1314),
                        command: .saveWorkspaceDocument(workspaceID: existing.id)
                    ))
                    XCTAssertEqual(saved.disposition, .applied)
                }
                if resolveCommand {
                    let outcome = try await client.resolveOrCreatePersistentWorkspace(
                        proposed,
                        fileURL: storageRoot.appendingPathComponent("MustNotCreate.json"),
                        canonicalRootPath: canonicalRootPath(folder)
                    )
                    XCTAssertEqual(outcome.disposition, .conflict)
                    XCTAssertEqual(outcome.diagnostic, "exact_root_selection_changed")
                    XCTAssertNil(outcome.workspace)
                } else {
                    let selection = try await client.exactRootSelection(canonicalRootPath: canonicalRootPath(folder))
                    XCTAssertEqual(selection, .changed)
                }
                await runtime.workspaceStore.testSetAfterExactRootSavedMarkerRead(nil)
                let stable = try await client.exactRootSelection(canonicalRootPath: canonicalRootPath(folder))
                guard case let .matched(selected) = stable else { return XCTFail("Expected stable saved match") }
                XCTAssertEqual(selected.document.workspaceID, existing.id)
            }
            let final = await client.snapshot()
            XCTAssertEqual(
                Set(final.workspaces.map(\.document.workspaceID)),
                Set(initial.workspaces.map(\.document.workspaceID))
            )
        }

        func testReplayedResolveOrCreateReturnsOriginalWorkspaceAfterResultDigestChanges() async throws {
            let profileIdentifier = "workspace-open-folder-reused-provenance-\(UUID().uuidString)"
            let runtime = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1302)
            let folder = try makeFolder(named: "ResolveOrCreateReplayMutation")
            let existing = WorkspaceModel(name: "Replay Winner", repoPaths: [folder.path])
            try await createAuthorityWorkspace(existing, using: client)
            let proposed = WorkspaceModel(name: "Replay Proposed", repoPaths: [folder.path])
            let canonicalRootPath = try canonicalRootPath(folder)
            let operationID = UUID()
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath,
                operationID: operationID,
                windowID: -1302
            )

            let first = await runtime.workspaceStore.execute(envelope)
            let originalDigest = try XCTUnwrap(first.resultingDigest)
            let currentSnapshot = await runtime.workspaceStore.workspaceSnapshot(existing.id)
            let current = try XCTUnwrap(currentSnapshot)
            var updated = existing
            updated.name = "Replay Winner Updated"
            updated.dateModified = Date()
            let mutation = try await client.replaceWorking(
                updated,
                fileURL: current.document.fileURL,
                expectedWorkspaceRevision: current.revisions.workingRevision
            )
            XCTAssertEqual(mutation.disposition, .applied)
            XCTAssertNotEqual(mutation.resultingDigest, originalDigest)

            let replay = await runtime.workspaceStore.execute(envelope)

            XCTAssertEqual(first.disposition, .unchanged)
            XCTAssertEqual(first.exactRootResolution, .reused)
            XCTAssertEqual(first.workspace?.document.workspaceID, existing.id)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.exactRootResolution, .reused)
            XCTAssertEqual(replay.workspace?.document.workspaceID, existing.id)
            XCTAssertEqual(replay.workspace?.document.contentDigest, mutation.resultingDigest)
            XCTAssertEqual(replay.resultingDigest, originalDigest)

            _ = await runtime.shutdown()
            domainRuntimes.removeAll { $0 === runtime }
            let restarted = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let replayAfterRestart = await restarted.workspaceStore.execute(envelope)

            XCTAssertEqual(replayAfterRestart.disposition, .deduplicated)
            XCTAssertEqual(replayAfterRestart.exactRootResolution, .reused)
            XCTAssertEqual(replayAfterRestart.workspace?.document.workspaceID, existing.id)
            XCTAssertEqual(replayAfterRestart.workspace?.document.contentDigest, mutation.resultingDigest)
            XCTAssertEqual(replayAfterRestart.resultingDigest, originalDigest)
        }

        func testReplayedResolveOrCreateReturnsWorkspaceUnavailableAfterResultDeletion() async throws {
            let profileIdentifier = "workspace-open-folder-deleted-replay-\(UUID().uuidString)"
            let runtime = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1303)
            let folder = try makeFolder(named: "ResolveOrCreateReplayDeletion")
            let existing = WorkspaceModel(name: "Deleted Replay Winner", repoPaths: [folder.path])
            try await createAuthorityWorkspace(existing, using: client)
            let proposed = WorkspaceModel(name: "Deleted Replay Proposed", repoPaths: [folder.path])
            let canonicalRootPath = try canonicalRootPath(folder)
            let operationID = UUID()
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath,
                operationID: operationID,
                windowID: -1303
            )

            let first = await runtime.workspaceStore.execute(envelope)
            let currentSnapshot = await runtime.workspaceStore.workspaceSnapshot(existing.id)
            let current = try XCTUnwrap(currentSnapshot)
            let catalog = await client.snapshot()
            let deletion = await client.delete(
                workspaceID: existing.id,
                expectedCatalogRevision: catalog.catalogRevision,
                expectedWorkspaceRevision: current.revisions.workingRevision
            )
            XCTAssertEqual(deletion.disposition, .applied)

            let replay = await runtime.workspaceStore.execute(envelope)
            let replayAgain = await runtime.workspaceStore.execute(envelope)

            XCTAssertEqual(replay.disposition, .failed)
            XCTAssertEqual(replay.errorCode, .workspaceUnavailable)
            XCTAssertEqual(replay.diagnostic, "recorded_result_workspace_deleted")
            XCTAssertNil(replay.workspace)
            XCTAssertEqual(replay.resultingDigest, first.resultingDigest)
            XCTAssertEqual(replayAgain, replay, "Unavailable replay must not overwrite the original successful operation")

            _ = await runtime.shutdown()
            domainRuntimes.removeAll { $0 === runtime }
            let restarted = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let replayAfterRestart = await restarted.workspaceStore.execute(envelope)
            let restartedCatalog = await restarted.workspaceStore.snapshot()

            XCTAssertEqual(replayAfterRestart.disposition, .failed)
            XCTAssertEqual(replayAfterRestart.errorCode, .workspaceUnavailable)
            XCTAssertEqual(replayAfterRestart.diagnostic, "recorded_result_workspace_deleted")
            XCTAssertNil(replayAfterRestart.workspace)
            XCTAssertFalse(restartedCatalog.workspaces.contains(where: {
                $0.document.workspaceID == proposed.id
            }))
        }

        func testExactRootReplayRejectsSuccessfulRecordsWithMissingOrInvalidResultFields() async throws {
            let malformedResults: [(missingFields: [String], provenance: String?)] = [
                (["resultingWorkspaceID"], nil),
                (["exactRootResolution"], nil),
                (["resultingWorkspaceID", "exactRootResolution"], nil),
                ([], "recoveryBlocked")
            ]
            for reuseExisting in [false, true] {
                for fixture in malformedResults {
                    let profileIdentifier = "workspace-open-folder-malformed-\(UUID().uuidString)"
                    let runtime = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
                    let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1304)
                    let folder = try makeFolder(named: "MalformedReplay-\(UUID().uuidString)")
                    let existing = WorkspaceModel(name: "Replay Winner", repoPaths: [folder.path])
                    if reuseExisting {
                        try await createAuthorityWorkspace(existing, using: client)
                    }
                    let proposed = WorkspaceModel(name: "Replay Proposed", repoPaths: [folder.path])
                    let expectedWorkspaceID = reuseExisting ? existing.id : proposed.id
                    let envelope = try resolveOrCreateEnvelope(
                        proposed,
                        canonicalRootPath: canonicalRootPath(folder),
                        operationID: UUID(),
                        windowID: -1304
                    )

                    let first = await runtime.workspaceStore.execute(envelope)
                    XCTAssertEqual(first.disposition, reuseExisting ? .unchanged : .applied)
                    XCTAssertEqual(first.exactRootResolution, reuseExisting ? .reused : .created)
                    XCTAssertEqual(first.workspace?.document.workspaceID, expectedWorkspaceID)
                    let journalURL = try workingJournalURL(workspaceID: expectedWorkspaceID)
                    _ = await runtime.shutdown()
                    domainRuntimes.removeAll { $0 === runtime }
                    try rewriteOperationResultFields(
                        removing: fixture.missingFields,
                        replacingProvenance: fixture.provenance,
                        operationID: envelope.operationID,
                        expectedWorkspaceID: expectedWorkspaceID,
                        from: journalURL
                    )
                    let malformedBytes = try Data(contentsOf: journalURL)

                    let restarted = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
                    let replay = await restarted.workspaceStore.execute(envelope)
                    let replayAgain = await restarted.workspaceStore.execute(envelope)
                    let catalog = await restarted.workspaceStore.snapshot()

                    XCTAssertEqual(replay.disposition, .failed, "Malformed result: \(fixture)")
                    XCTAssertEqual(replay.errorCode, .invalidDocument)
                    XCTAssertEqual(replay.diagnostic, "exact_root_record_missing_result_identity_or_provenance")
                    XCTAssertNil(replay.workspace)
                    XCTAssertEqual(replay.resultingDigest, first.resultingDigest)
                    XCTAssertEqual(replayAgain, replay)
                    XCTAssertTrue(catalog.workspaces.contains { $0.document.workspaceID == expectedWorkspaceID })
                    if reuseExisting {
                        XCTAssertFalse(catalog.workspaces.contains { $0.document.workspaceID == proposed.id })
                    }
                    XCTAssertEqual(try Data(contentsOf: journalURL), malformedBytes, "Replay must not repair or overwrite the record")
                    _ = await restarted.shutdown()
                    domainRuntimes.removeAll { $0 === restarted }
                }
            }
        }

        func testLegacyGenericCreateReplaysWithoutResultIdentityOrProvenance() async throws {
            let profileIdentifier = "workspace-open-folder-generic-legacy-\(UUID().uuidString)"
            let runtime = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let folder = try makeFolder(named: "GenericLegacyReplay")
            let workspace = WorkspaceModel(name: "Generic Legacy", repoPaths: [folder.path])
            let document = try DomainWorkspaceDocument.decode(
                documentBytes: JSONEncoder().encode(workspace),
                fileURL: authorityWorkspaceFileURL(workspace.id)
            )
            let envelope = DomainWorkspaceCommandEnvelope(
                operationID: UUID(),
                origin: .appPresentation(windowID: -1304),
                command: .createWorkspace(document)
            )
            let first = await runtime.workspaceStore.execute(envelope)
            XCTAssertEqual(first.disposition, .applied)
            XCTAssertNil(first.exactRootResolution)
            let journalURL = try workingJournalURL(workspaceID: workspace.id)
            _ = await runtime.shutdown()
            domainRuntimes.removeAll { $0 === runtime }
            try rewriteOperationResultFields(
                removing: ["resultingWorkspaceID", "exactRootResolution"],
                operationID: envelope.operationID,
                expectedWorkspaceID: workspace.id,
                from: journalURL
            )

            let restarted = try await makeDomainRuntime(profileIdentifier: profileIdentifier)
            let replay = await restarted.workspaceStore.execute(envelope)

            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertNil(replay.errorCode)
            XCTAssertNil(replay.exactRootResolution)
            XCTAssertEqual(replay.workspace?.document.workspaceID, workspace.id)
            XCTAssertEqual(replay.resultingDigest, first.resultingDigest)
        }

        func testExactRootFailureReplaysWithoutSuccessIdentityOrProvenance() async throws {
            let runtime = try await makeDomainRuntime()
            let folder = try makeFolder(named: "InvalidExactRootReplay")
            let proposed = WorkspaceModel(name: "Must Not Be Created", repoPaths: [folder.path])
            let envelope = try resolveOrCreateEnvelope(
                proposed,
                canonicalRootPath: canonicalRootPath(folder) + "/different-root",
                operationID: UUID(),
                windowID: -1304
            )

            let first = await runtime.workspaceStore.execute(envelope)
            let replay = await runtime.workspaceStore.execute(envelope)

            XCTAssertEqual(first.disposition, .invalid)
            XCTAssertNil(first.workspace)
            XCTAssertNil(first.exactRootResolution)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.errorCode, .invalidDocument)
            XCTAssertEqual(replay.diagnostic, "folder_open_root_mismatch")
            XCTAssertNil(replay.workspace)
            XCTAssertNil(replay.exactRootResolution)
        }

        func testAuthorityClientDeterministicWorkspaceEncodingDeduplicatesEqualModelsAndRejectsChangedModel() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1305)
            let folder = try makeFolder(named: "DeterministicAuthorityEncoding")
            let stableWorkspaceID = try workspaceID(1305)
            let seed = WorkspaceModel(
                id: stableWorkspaceID,
                name: "Deterministic Seed",
                repoPaths: [folder.path]
            )
            try await createAuthorityWorkspace(seed, using: client)
            let authoritativeSnapshot = await runtime.workspaceStore.workspaceSnapshot(stableWorkspaceID)
            let authoritative = try XCTUnwrap(authoritativeSnapshot)

            let sliceEntries = [
                ("alpha.swift", [LineRange(start: 1, end: 3, description: "alpha")]),
                ("beta.swift", [LineRange(start: 5, end: 8, description: "beta")]),
                ("gamma.swift", [LineRange(start: 13, end: 21, description: "gamma")]),
                ("zeta.swift", [LineRange(start: 34, end: 55, description: "zeta")])
            ]
            var firstSlices: [String: [LineRange]] = [:]
            for (path, ranges) in sliceEntries.reversed() {
                firstSlices[path] = ranges
            }
            var secondSlices: [String: [LineRange]] = [:]
            for (path, ranges) in sliceEntries {
                secondSlices[path] = ranges
            }

            let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
            let tabID = try XCTUnwrap(
                UUID(uuidString: "33333333-3333-3333-3333-333333333333")
            )
            let selectedPromptID = try XCTUnwrap(
                UUID(uuidString: "44444444-4444-4444-4444-444444444444")
            )
            func replacementWorkspace(slices: [String: [LineRange]]) -> WorkspaceModel {
                let tab = ComposeTabState(
                    id: tabID,
                    name: "T1",
                    lastModified: fixedDate,
                    selection: StoredSelection(slices: slices),
                    promptText: "stable prompt",
                    selectedMetaPromptIDs: [selectedPromptID]
                )
                return WorkspaceModel(
                    id: stableWorkspaceID,
                    dateModified: fixedDate,
                    name: "Deterministic Replacement",
                    repoPaths: [folder.path],
                    lastUsed: fixedDate,
                    currentPromptText: "stable prompt",
                    selectedMetaPromptIDs: [selectedPromptID],
                    composeTabs: [tab],
                    activeComposeTabID: tabID
                )
            }

            let firstModel = replacementWorkspace(slices: firstSlices)
            let equalModel = replacementWorkspace(slices: secondSlices)
            XCTAssertEqual(firstModel, equalModel, "The fixture must construct equal models independently")

            let operationID = UUID()
            let expectedRevision = authoritative.revisions.workingRevision
            let mutationGate = WorkspaceRootMutationTestGate()
            await runtime.workspaceStore.testSetAfterWorkspaceMutationGateAcquired { workspaceID in
                guard workspaceID == stableWorkspaceID else { return }
                await mutationGate.pauseUntilReleased()
            }
            defer {
                Task {
                    await runtime.workspaceStore.testSetAfterWorkspaceMutationGateAcquired(nil)
                }
            }

            async let firstRequest = client.replaceWorking(
                firstModel,
                fileURL: authoritative.document.fileURL,
                expectedWorkspaceRevision: expectedRevision,
                operationID: operationID
            )
            await mutationGate.waitUntilPaused()
            async let replayRequest = client.replaceWorking(
                equalModel,
                fileURL: authoritative.document.fileURL,
                expectedWorkspaceRevision: expectedRevision,
                operationID: operationID
            )
            await Task.yield()
            await mutationGate.release()
            let (first, replay) = try await (firstRequest, replayRequest)
            let mutationGateEntryCount = await mutationGate.entryCount()

            func sortedWorkspaceBytes(_ workspace: WorkspaceModel) throws -> Data {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                return try encoder.encode(workspace)
            }
            let expectedFirstBytes = try sortedWorkspaceBytes(firstModel)
            let expectedEqualBytes = try sortedWorkspaceBytes(equalModel)
            let expectedDocument = try DomainWorkspaceDocument.decode(
                documentBytes: expectedFirstBytes,
                fileURL: authoritative.document.fileURL
            )
            let actualDocument = try XCTUnwrap(first.workspace?.document)
            let serializedDocument = String(decoding: actualDocument.documentBytes, as: UTF8.self)
            let alphaIndex = try XCTUnwrap(serializedDocument.range(of: "\"alpha.swift\"")?.lowerBound)
            let betaIndex = try XCTUnwrap(serializedDocument.range(of: "\"beta.swift\"")?.lowerBound)
            let gammaIndex = try XCTUnwrap(serializedDocument.range(of: "\"gamma.swift\"")?.lowerBound)
            let zetaIndex = try XCTUnwrap(serializedDocument.range(of: "\"zeta.swift\"")?.lowerBound)

            XCTAssertEqual(expectedFirstBytes, expectedEqualBytes)
            XCTAssertEqual(actualDocument.documentBytes, expectedFirstBytes)
            XCTAssertLessThan(alphaIndex, betaIndex)
            XCTAssertLessThan(betaIndex, gammaIndex)
            XCTAssertLessThan(gammaIndex, zetaIndex)
            XCTAssertEqual(first.disposition, .applied)
            XCTAssertEqual(first.resultingDigest, expectedDocument.contentDigest)
            XCTAssertEqual(actualDocument.contentDigest, expectedDocument.contentDigest)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.resultingDigest, first.resultingDigest)
            XCTAssertEqual(replay.workspace?.document.contentDigest, first.resultingDigest)
            XCTAssertEqual(
                mutationGateEntryCount,
                2,
                "Both equal replacements must reach the mutation gate before replay deduplication"
            )

            var changedModel = firstModel
            changedModel.name = "Changed Replacement"
            let collision = try await client.replaceWorking(
                changedModel,
                fileURL: authoritative.document.fileURL,
                expectedWorkspaceRevision: expectedRevision,
                operationID: operationID
            )
            XCTAssertEqual(collision.disposition, .invalid)
            XCTAssertEqual(collision.errorCode, .operationIDCollision)
            XCTAssertEqual(collision.diagnostic, "operation_id_reused_with_different_command")
        }

        func testExplicitCreationStillAllowsPersistentDuplicateRoots() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "IntentionalDuplicateRoot")
            let first = manager.createWorkspace(name: "Intentional One", repoPaths: [folder.path])
            let second = manager.createWorkspace(name: "Intentional Two", repoPaths: [folder.path])
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            var matches: [WorkspaceModel] = []

            while clock.now < deadline {
                if let snapshot = await manager.workspaceRoutingCatalogSnapshot() {
                    matches = snapshot.filter {
                        WorkspaceFolderOpenResolver.containsExactRoot(folder.path, in: $0)
                    }
                    if matches.count == 2 {
                        break
                    }
                }
                try await clock.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(Set(matches.map(\.id)), [first.id, second.id])
        }

        func testReopeningExistingWorkspacePreservesStateAndInventory() async throws {
            let manager = makeManager(isolateChatSelection: true)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "ExistingProject")
            let selectedFile = folder.appendingPathComponent("README.md").path
            let chatID = UUID()
            let preservedTab = ComposeTabState(
                name: "Review",
                activeChatSessionID: chatID,
                selection: StoredSelection(selectedPaths: [selectedFile]),
                promptText: "Preserve this prompt"
            )
            let secondaryTab = ComposeTabState(name: "Follow-up", promptText: "Second tab")
            let preset = WorkspacePreset(
                name: "Review preset",
                selectedFilePaths: [selectedFile]
            )
            let copyPresetID = UUID()
            let existing = WorkspaceModel(
                name: "Existing Project",
                repoPaths: [folder.path],
                presets: [preset],
                activePresetID: preset.id,
                currentPromptText: preservedTab.promptText,
                copyPresetId: copyPresetID,
                composeTabs: [preservedTab, secondaryTab],
                activeComposeTabID: preservedTab.id
            )
            let workspaceFile = try manager.saveWorkspaceToFile(existing)
            await WorkspaceDiskWriterComposition.processWriter.flush(url: workspaceFile)
            let chat = ChatSession(id: chatID, workspaceID: existing.id, composeTabID: preservedTab.id, name: "Saved review")
            _ = try await ChatDataService().saveChatSession(chat, for: existing)
            manager.workspaces.append(WorkspaceModel(
                id: existing.id,
                dateModified: existing.dateModified,
                name: existing.name,
                repoPaths: existing.repoPaths
            ))
            XCTAssertNotEqual(manager.activeWorkspaceID, existing.id)
            let countBeforeOpen = manager.workspaces.count
            let normalizedVariant = URL(
                fileURLWithPath: folder.path + "/../ExistingProject/"
            )

            try await manager.openWorkspace(
                fromFolderURL: normalizedVariant,
                behavior: .createNewWorkspace
            )

            let reopened = try XCTUnwrap(manager.activeWorkspace)
            XCTAssertEqual(reopened.id, existing.id)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen)
            XCTAssertEqual(reopened.composeTabs, [preservedTab, secondaryTab])
            XCTAssertEqual(reopened.activeComposeTabID, preservedTab.id)
            XCTAssertEqual(reopened.composeTabs.first?.selection.selectedPaths, [selectedFile])
            XCTAssertEqual(reopened.composeTabs.first?.promptText, "Preserve this prompt")
            XCTAssertEqual(reopened.currentPromptText, "Preserve this prompt")
            XCTAssertEqual(reopened.presets, [preset])
            XCTAssertEqual(reopened.activePresetID, preset.id)
            XCTAssertEqual(reopened.copyPresetId, copyPresetID)
        }

        func testReopeningExistingWorkspacePreservesStateThroughDomainAuthority() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1306)
            let manager = makeManager(domainRuntime: runtime, isolateChatSelection: true)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "DomainExistingProject")
            let selectedFile = folder.appendingPathComponent("README.md").path
            let chatID = UUID()
            let preservedTab = ComposeTabState(
                name: "Review",
                activeChatSessionID: chatID,
                selection: StoredSelection(selectedPaths: [selectedFile]),
                promptText: "Preserve this prompt"
            )
            let secondaryTab = ComposeTabState(name: "Follow-up", promptText: "Second tab")
            let preset = WorkspacePreset(
                name: "Review preset",
                selectedFilePaths: [selectedFile]
            )
            let copyPresetID = UUID()
            let existing = WorkspaceModel(
                name: "Domain Existing Project",
                repoPaths: [folder.path],
                presets: [preset],
                activePresetID: preset.id,
                currentPromptText: preservedTab.promptText,
                copyPresetId: copyPresetID,
                composeTabs: [preservedTab, secondaryTab],
                activeComposeTabID: preservedTab.id
            )

            try await saveAuthoritativeWorkspace(existing, using: client)
            let chat = ChatSession(id: chatID, workspaceID: existing.id, composeTabID: preservedTab.id, name: "Saved review")
            _ = try await ChatDataService().saveChatSession(chat, for: existing)
            try await waitUntil {
                manager.workspace(withID: existing.id)?.composeTabs == [preservedTab, secondaryTab]
            }
            XCTAssertNotEqual(manager.activeWorkspaceID, existing.id)
            let countBeforeOpen = manager.workspaces.count

            try await manager.openWorkspace(
                fromFolderURL: folder,
                behavior: .createNewWorkspace
            )

            let reopened = try XCTUnwrap(manager.activeWorkspace)
            XCTAssertEqual(reopened.id, existing.id)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen)
            XCTAssertEqual(reopened.composeTabs, [preservedTab, secondaryTab])
            XCTAssertEqual(reopened.activeComposeTabID, preservedTab.id)
            XCTAssertEqual(reopened.composeTabs.first?.selection.selectedPaths, [selectedFile])
            XCTAssertEqual(reopened.composeTabs.first?.promptText, "Preserve this prompt")
            XCTAssertEqual(reopened.currentPromptText, "Preserve this prompt")
            XCTAssertEqual(reopened.presets, [preset])
            XCTAssertEqual(reopened.activePresetID, preset.id)
            XCTAssertEqual(reopened.copyPresetId, copyPresetID)
        }

        func testReopeningCurrentFolderPreservesVisibleTabOverSavedSelection() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            let bridge = try XCTUnwrap(domainBridges.last)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "KeepSelectedTab")
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1919)
            let older = ComposeTabState(name: "Saved selection", promptText: "Older prompt")
            let visible = ComposeTabState(name: "Window selection", promptText: "Current prompt")
            let workspace = WorkspaceModel(
                name: "Existing workspace", repoPaths: [folder.path],
                composeTabs: [older, visible], activeComposeTabID: older.id
            )
            try await createAuthorityWorkspace(workspace, using: client)
            try await waitUntil { manager.workspace(withID: workspace.id) != nil }
            let projected = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let switched = await manager.switchWorkspace(to: projected, saveState: false)
            XCTAssertTrue(switched.didSwitch)
            await manager.promptViewModel.switchComposeTab(visible.id)
            await manager.debugDrainScheduledSaves()
            XCTAssertEqual(manager.promptViewModel.activeComposeTabID, visible.id)
            await bridge.stopAndJoinForTesting()

            let latest = await client.canonicalWorkspaceSnapshot(workspace.id)
            let snapshot = try XCTUnwrap(latest)
            var peer = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            peer.activeComposeTabID = older.id
            peer.dateModified = Date()
            try await saveAuthoritativeWorkspace(peer, using: client)
            try await manager.openWorkspace(fromFolderURL: folder, behavior: .createNewWorkspace)

            XCTAssertEqual(manager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(manager.activeWorkspace?.activeComposeTabID, visible.id)
            XCTAssertEqual(manager.promptViewModel.activeComposeTabID, visible.id)
            XCTAssertEqual(manager.promptViewModel.promptText, visible.promptText)
            let canonical = await client.canonicalWorkspaceSnapshot(workspace.id)
            XCTAssertEqual(canonical?.document.metadata.activeContextID, older.id)
        }

        func testInteractiveReuseReloadsStaleActiveAuthorityProjection() async throws {
            try await assertInteractiveStaleActivation(metadataPublished: false, refreshBlocked: false)
        }

        func testInteractiveReuseReloadsStaleLoadedRootsWithCurrentMetadata() async throws {
            try await assertInteractiveStaleActivation(metadataPublished: true, refreshBlocked: false)
        }

        func testInteractiveStaleSameIDActivationReportsRefreshBlockWithoutDuplicate() async throws {
            try await assertInteractiveStaleActivation(metadataPublished: false, refreshBlocked: true)
        }

        private func assertInteractiveStaleActivation(metadataPublished: Bool, refreshBlocked: Bool) async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1307)
            let authorityManager = makeManager(domainRuntime: runtime)
            let targetManager = makeManager(domainRuntime: runtime)
            let targetBridge = try XCTUnwrap(domainBridges.last)
            await authorityManager.awaitInitialized()
            await targetManager.awaitInitialized()
            let originalFolder = try makeFolder(named: "InteractiveStaleOriginal")
            let requestedFolder = try makeFolder(named: "InteractiveStaleRequested")
            let originalFile = originalFolder.appendingPathComponent("Original.swift")
            let requestedFile = requestedFolder.appendingPathComponent("Requested.swift")
            try Data("let original = true\n".utf8).write(to: originalFile)
            try Data("let requested = true\n".utf8).write(to: requestedFile)
            let workspace = WorkspaceModel(
                name: "Interactive Stale",
                repoPaths: [originalFolder.path]
            )
            try await saveAuthoritativeWorkspace(workspace, using: client)
            try await waitUntil {
                targetManager.workspace(withID: workspace.id)?.repoPaths == [originalFolder.path]
            }
            let projectedWorkspace = try XCTUnwrap(targetManager.workspace(withID: workspace.id))
            let initialSwitch = await targetManager.switchWorkspace(
                to: projectedWorkspace,
                saveState: false,
                reason: "interactiveStaleFixture"
            )
            XCTAssertEqual(initialSwitch, .switched)
            // File view models are lazy; query the loaded workspace index before checking the UI projection.
            let loadedOriginal = await targetManager.fileManager.findFile(atPath: originalFile.path)
            XCTAssertNotNil(loadedOriginal)
            let countBeforeOpen = targetManager.workspaces.count
            let catalogBeforeOpen = await client.snapshot()
            targetBridge.stop()
            var replacement = workspace
            replacement.repoPaths = [requestedFolder.path]
            replacement.dateModified = Date()
            try await saveAuthoritativeWorkspace(replacement, using: client)
            XCTAssertEqual(targetManager.activeWorkspace?.repoPaths, [originalFolder.path])

            if metadataPublished {
                let index = try XCTUnwrap(targetManager.workspaces.firstIndex { $0.id == workspace.id })
                targetManager.workspaces[index] = replacement
            }
            XCTAssertTrue(targetManager.fileManager.rootFolders.contains { $0.fullPath == originalFolder.path })
            targetManager.isRefreshing = refreshBlocked
            defer { targetManager.isRefreshing = false }
            do {
                try await targetManager.openWorkspace(
                    fromFolderURL: requestedFolder,
                    behavior: .createNewWorkspace
                )
                XCTAssertFalse(refreshBlocked, "Stale same-ID activation must report the refresh block")
            } catch let WorkspaceOpenError.activationBlocked(workspaceID, creationCommitted, reason) {
                XCTAssertTrue(refreshBlocked)
                XCTAssertEqual(workspaceID, workspace.id)
                XCTAssertFalse(creationCommitted)
                XCTAssertEqual(reason, "Cannot reload the active workspace while refresh is in progress.")
            }

            XCTAssertEqual(targetManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(targetManager.activeWorkspace?.repoPaths, [requestedFolder.path])
            XCTAssertEqual(targetManager.workspaces.count, countBeforeOpen)
            let catalogAfterOpen = await client.snapshot()
            XCTAssertEqual(catalogAfterOpen.workspaces.count, catalogBeforeOpen.workspaces.count)
            XCTAssertEqual(catalogAfterOpen.workspaces.count(where: { $0.document.workspaceID == workspace.id }), 1)
            if refreshBlocked {
                XCTAssertTrue(targetManager.fileManager.rootFolders.contains { $0.fullPath == originalFolder.path })
                XCTAssertFalse(targetManager.fileManager.rootFolders.contains { $0.fullPath == requestedFolder.path })
                XCTAssertNotNil(targetManager.fileManager.findFileByFullPath(originalFile.path))
                XCTAssertNil(targetManager.fileManager.findFileByFullPath(requestedFile.path))
                return
            }
            XCTAssertTrue(targetManager.fileManager.rootFolders.contains { $0.fullPath == requestedFolder.path })
            XCTAssertFalse(targetManager.fileManager.rootFolders.contains { $0.fullPath == originalFolder.path })
            let loadedRequested = await targetManager.fileManager.findFile(atPath: requestedFile.path)
            XCTAssertNotNil(loadedRequested)
            XCTAssertNil(targetManager.fileManager.findFileByFullPath(originalFile.path))
            await targetManager.fileManager.selectFiles(withPaths: [requestedFile.path])
            XCTAssertEqual(targetManager.fileManager.selectedFiles.map(\.fullPath), [requestedFile.path])
        }

        func testFolderReusePreservesDraftEditedDuringResolution() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let bridge = try XCTUnwrap(domainBridges.last)
            await bridge.stopAndJoinForTesting()
            let folder = try makeFolder(named: "FolderDraft")
            let created = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(fromFolderURL: folder)
            let id = created.workspace.id
            var tab = try XCTUnwrap(created.workspace.composeTabs.first)
            tab.promptText = "unsaved while opening the folder"
            let draft = tab
            manager.setPersistentFolderOpenDidSnapshotHandlerForTesting {
                XCTAssertTrue(manager.updateComposeTabStoredOnly(draft, inWorkspaceID: id))
            }
            defer { manager.setPersistentFolderOpenDidSnapshotHandlerForTesting(nil) }

            let result = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(fromFolderURL: folder)

            XCTAssertEqual(result.provenance, .reused)
            XCTAssertEqual(result.workspace.id, id)
            XCTAssertEqual(result.workspace.composeTabs.first?.promptText, draft.promptText)
            XCTAssertEqual(manager.workspace(withID: id)?.composeTabs.first?.promptText, draft.promptText)

            manager.setPersistentFolderOpenDidSnapshotHandlerForTesting(nil)
            let reopened = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(fromFolderURL: folder)
            XCTAssertEqual(reopened.workspace.composeTabs.first?.promptText, draft.promptText)
            XCTAssertEqual(manager.workspace(withID: id)?.composeTabs.first?.promptText, draft.promptText)
            XCTAssertNotNil(manager.fullDocumentWriteBaseline(workspaceID: id))
        }

        func testFolderResolutionDoesNotReviveRemovedRow() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let bridge = try XCTUnwrap(domainBridges.last)
            await bridge.stopAndJoinForTesting()
            let folder = try makeFolder(named: "RemovedWhileOpening")
            let created = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(fromFolderURL: folder)
            let id = created.workspace.id
            manager.setPersistentFolderOpenDidSnapshotHandlerForTesting {
                manager.workspaces.removeAll { $0.id == id }
            }
            defer { manager.setPersistentFolderOpenDidSnapshotHandlerForTesting(nil) }

            do {
                _ = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(fromFolderURL: folder)
                XCTFail("A stale result republished a removed workspace")
            } catch PersistentFolderOpenError.authorityConflictUnresolved {}
            XCTAssertNil(manager.workspace(withID: id))
        }

        func testManagerResolutionExposesCreatedAndReusedProvenance() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "ManagerResolutionProvenance")

            let created = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(
                fromFolderURL: folder
            )
            let reused = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(
                fromFolderURL: folder
            )

            XCTAssertEqual(created.provenance, .created)
            XCTAssertTrue(created.creationCommitted)
            XCTAssertEqual(reused.provenance, .reused)
            XCTAssertFalse(reused.creationCommitted)
            XCTAssertEqual(reused.workspace.id, created.workspace.id)
            XCTAssertNotEqual(reused.operationID, created.operationID)
        }

        func testManagerDecodesRecoveryBlockedResolution() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1320)
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "ManagerRecoveryBlocked")
            let retired = try WorkspaceModel(
                id: workspaceID(50),
                name: "Manager Incomplete Restore",
                repoPaths: [folder.path],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: workspaceID(999)
            )
            try await createAuthorityWorkspace(retired, using: client)
            let authoritySnapshot = await client.workspaceSnapshot(retired.id)
            let retiredSnapshot = try XCTUnwrap(authoritySnapshot)
            var restoredWorking = retired
            restoredWorking.isHiddenInMenus = false
            restoredWorking.consolidatedIntoWorkspaceID = nil
            let working = try await client.replaceWorking(
                restoredWorking,
                fileURL: retiredSnapshot.document.fileURL,
                expectedWorkspaceRevision: retiredSnapshot.revisions.workingRevision
            )
            XCTAssertEqual(working.disposition, .applied)

            do {
                _ = try await manager.resolveOrCreatePersistentWorkspaceWithProvenance(
                    fromFolderURL: folder
                )
                XCTFail("Expected the incomplete restore to block manager resolution")
            } catch let error as DomainWorkspaceAuthorityOperationError {
                XCTAssertEqual(error.outcome.disposition, .conflict)
                XCTAssertEqual(error.outcome.errorCode, .stateConflict)
                XCTAssertEqual(error.outcome.exactRootResolution, .recoveryBlocked)
                XCTAssertEqual(error.outcome.diagnostic, "exact_root_restoration_incomplete")
            }
            XCTAssertEqual(
                manager.domainWorkspaceAuthorityIssue?.diagnostic,
                "exact_root_restoration_incomplete"
            )
        }

        func testCreatedWorkspaceActivationBlockReportsCommittedCreationWithoutRollback() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "CreatedThenBlocked")
            let activeIDBeforeOpen = manager.activeWorkspaceID
            manager.isRefreshing = true
            defer { manager.isRefreshing = false }
            var createdWorkspaceID: UUID?

            do {
                try await manager.openWorkspace(
                    fromFolderURL: folder,
                    behavior: .createNewWorkspace
                )
                XCTFail("Expected activation to be blocked after creation")
            } catch let WorkspaceOpenError.activationBlocked(workspaceID, creationCommitted, reason) {
                createdWorkspaceID = workspaceID
                XCTAssertTrue(creationCommitted)
                XCTAssertEqual(reason, "Cannot switch workspaces while refresh is in progress.")
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            let workspaceID = try XCTUnwrap(createdWorkspaceID)
            let snapshot = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == workspaceID
            }))
            XCTAssertTrue(manager.workspaces.contains(where: { $0.id == workspaceID }))
            XCTAssertEqual(manager.activeWorkspaceID, activeIDBeforeOpen)
        }

        func testDirectAddFolderCreationBlockReportsCommittedCreation() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "DirectAddFolderCreatedThenBlocked")
            manager.isRefreshing = true
            defer { manager.isRefreshing = false }
            var createdWorkspaceID: UUID?

            do {
                try await manager.addFolder(folder)
                XCTFail("Expected direct add-folder activation to be blocked after creation")
            } catch let WorkspaceOpenError.activationBlocked(workspaceID, creationCommitted, reason) {
                createdWorkspaceID = workspaceID
                XCTAssertTrue(creationCommitted)
                XCTAssertEqual(reason, "Cannot switch workspaces while refresh is in progress.")
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            let workspaceID = try XCTUnwrap(createdWorkspaceID)
            let snapshot = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == workspaceID
            }))
            XCTAssertNotEqual(manager.activeWorkspaceID, workspaceID)
        }

        func testLegacyCreatedWorkspaceActivationBlockDoesNotClaimCommittedCreation() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "LegacyCreatedThenBlocked")
            manager.isRefreshing = true
            defer { manager.isRefreshing = false }

            do {
                try await manager.openWorkspace(
                    fromFolderURL: folder,
                    behavior: .createNewWorkspace
                )
                XCTFail("Expected activation to be blocked after legacy creation")
            } catch let WorkspaceOpenError.activationBlocked(_, creationCommitted, reason) {
                XCTAssertFalse(creationCommitted)
                XCTAssertEqual(reason, "Cannot switch workspaces while refresh is in progress.")
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        func testPersistentUnownedWorkspaceIsRejectedForActivation() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let bridge = try XCTUnwrap(domainBridges.last)
            await bridge.awaitInitialProjection()
            let folder = try makeFolder(named: "PersistentUnownedActivation")
            let unowned = WorkspaceModel(
                name: "Persistent Unowned",
                repoPaths: [folder.path]
            )
            manager.workspaces.append(unowned)
            let activeIDBeforeSwitch = manager.activeWorkspaceID

            let result = await manager.switchWorkspace(
                to: unowned,
                saveState: false,
                reason: "persistentUnownedFixture"
            )

            guard case let .blocked(reason) = result else {
                return XCTFail("Expected authority-absent persistent activation to be blocked")
            }
            XCTAssertTrue(reason.contains("could not be verified for activation"))
            XCTAssertEqual(manager.activeWorkspaceID, activeIDBeforeSwitch)
        }

        func testFailedPersistentCreationBlocksSwitchWithOriginalFailureBeforeActivation() async throws {
            try await assertFailedCreationBlocksActivation(useRequestAPI: true)
        }

        func testInternalSwitchBlocksFailedCreationBeforeActivation() async throws {
            try await assertFailedCreationBlocksActivation(useRequestAPI: false)
        }

        private func assertFailedCreationBlocksActivation(useRequestAPI: Bool) async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "FailedCreationBarrier")
            let activeIDBeforeCreation = manager.activeWorkspaceID
            let activeRootsBeforeCreation = manager.activeWorkspace?.repoPaths
            let snapshotBeforeCreation = await runtime.workspaceStore.snapshot()
            let gate = WorkspaceRootMutationTestGate()
            var injectedFailure: DomainWorkspaceAuthorityOperationError?
            var creationExecutions = 0
            manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { _, operationID in
                creationExecutions += 1
                let failure = self.creationFailure(operationID: operationID, catalogRevision: snapshotBeforeCreation.catalogRevision)
                injectedFailure = failure
                await gate.pauseUntilReleased()
                throw failure
            }
            var activationAdmissions: [UUID] = []
            manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting {
                activationAdmissions.append($0)
            }
            defer {
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil
                manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting(nil)
                Task { await gate.release() }
            }

            let workspace = manager.createWorkspace(
                name: "Failed Creation Barrier",
                repoPaths: [folder.path]
            )
            await gate.waitUntilPaused()
            let root = WorkspaceRootSetKey(paths: [folder.path])
            let publication = try XCTUnwrap(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: root
            ))
            let expectedFailure = try XCTUnwrap(injectedFailure)
            XCTAssertEqual(expectedFailure.outcome.operationID, publication.operationID)

            var switchTask: Task<WorkspaceSwitchResult, Never>?
            await withCheckedContinuation { started in
                switchTask = Task { @MainActor in
                    started.resume()
                    // The test resumes only once this actor turn suspends in the creation join.
                    if useRequestAPI {
                        return await manager.requestWorkspaceSwitch(
                            to: workspace, saveState: false, reason: "failedCreationBarrierFixture"
                        )
                    }
                    return await manager.switchWorkspace(
                        to: workspace, saveState: false, reason: "failedCreationBarrierFixture"
                    )
                }
            }
            await gate.release()
            var originalFailure: DomainWorkspaceAuthorityOperationError?
            do {
                _ = try await publication.join()
                XCTFail("Expected the original creation task to fail")
            } catch let error as DomainWorkspaceAuthorityOperationError {
                originalFailure = error
                XCTAssertEqual(error.outcome.operationID, publication.operationID)
                XCTAssertEqual(error.outcome, expectedFailure.outcome)
            }
            let failure = try XCTUnwrap(originalFailure)
            let pendingSwitch = try XCTUnwrap(switchTask)
            let result = await pendingSwitch.value
            guard case let .blocked(reason) = result else {
                return XCTFail("Expected creation failure to block activation, got \(result)")
            }
            XCTAssertTrue(reason.contains(failure.localizedDescription), reason)
            XCTAssertTrue(reason.contains(workspace.id.uuidString), reason)
            XCTAssertTrue(reason.contains(publication.operationID.uuidString), reason)
            if useRequestAPI {
                XCTAssertEqual(manager.pendingWorkspaceSwitchBlockedNotice?.message, reason)
            } else {
                XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
            }
            XCTAssertTrue(activationAdmissions.isEmpty, "Failed creation must not take an activation lease")
            XCTAssertEqual(creationExecutions, 1)
            XCTAssertEqual(manager.activeWorkspaceID, activeIDBeforeCreation)
            XCTAssertEqual(manager.activeWorkspace?.repoPaths, activeRootsBeforeCreation)
            let snapshot = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(snapshot.workspaces.contains { $0.document.workspaceID == workspace.id })
            XCTAssertNil(manager.pendingPersistentWorkspacePublication(workspaceID: workspace.id, exactRoot: root))
        }

        func testRetainedCreationFailureSurvivesCompletionAndProjectionWithoutOwningSibling() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            // This fixture applies real snapshots explicitly, without a competing subscription turn.
            let bridge = try XCTUnwrap(domainBridges.last)
            await bridge.stopAndJoinForTesting()
            let failedFolder = try makeFolder(named: "RetainedFailedCreation")
            let siblingFolder = try makeFolder(named: "RetainedSiblingCreation")
            let baseline = await runtime.workspaceStore.snapshot()
            let activeID = manager.activeWorkspaceID
            let activeRoots = manager.activeWorkspace?.repoPaths
            let activeTabs = manager.activeWorkspace?.composeTabs
            let activeTabID = manager.activeWorkspace?.activeComposeTabID
            let siblingGate = WorkspaceRootMutationTestGate()
            var failedWorkspaceID: UUID?
            var expectedFailure: DomainWorkspaceAuthorityOperationError?
            manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { workspaceID, operationID in
                if workspaceID == failedWorkspaceID {
                    let failure = self.creationFailure(operationID: operationID, catalogRevision: baseline.catalogRevision)
                    expectedFailure = failure
                    throw failure
                }
                await siblingGate.pauseUntilReleased()
            }
            defer {
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil
                Task { await siblingGate.release() }
            }
            let failed = try manager.createPersistentWorkspace(name: "Retained Failure", repoPaths: [failedFolder.path])
            failedWorkspaceID = failed.workspaceID
            let sibling = try manager.createPersistentWorkspace(name: "Retained Sibling", repoPaths: [siblingFolder.path])
            await siblingGate.waitUntilPaused()
            // Drain first: the original task has completed and registry ownership has been dropped.
            await manager.finishWorkspaceCreation(workspaceIDs: [failed.workspaceID])
            let failure = try XCTUnwrap(expectedFailure)
            let failedRoot = WorkspaceRootSetKey(paths: [failedFolder.path])
            let siblingRoot = WorkspaceRootSetKey(paths: [siblingFolder.path])
            XCTAssertNil(manager.pendingPersistentWorkspacePublication(workspaceID: failed.workspaceID, exactRoot: failedRoot))
            XCTAssertNotNil(manager.workspace(withID: failed.workspaceID))
            do {
                _ = try await failed.publishedWorkspace()
                XCTFail("Completed failed creation must not become successful")
            } catch let error as DomainWorkspaceAuthorityOperationError {
                XCTAssertEqual(error.outcome, failure.outcome)
            }

            // Use a real accepted catalog snapshot: absence removes only the completed local creation.
            try await applyCanonicalProjection(runtime.workspaceStore.snapshot(), to: manager)
            XCTAssertNil(manager.workspace(withID: failed.workspaceID))
            XCTAssertNotNil(manager.workspace(withID: sibling.workspaceID))
            let siblingToken = try XCTUnwrap(manager.pendingPersistentWorkspacePublication(workspaceID: sibling.workspaceID, exactRoot: siblingRoot))
            XCTAssertEqual(siblingToken.operationID, sibling.operationID)
            XCTAssertNotEqual(sibling.operationID, failed.operationID)
            do {
                _ = try await failed.publishedWorkspace()
                XCTFail("Catalog absence must not replace the original failure")
            } catch let error as DomainWorkspaceAuthorityOperationError {
                XCTAssertEqual(error.outcome, failure.outcome)
                XCTAssertEqual(error.outcome.operationID, failed.operationID)
            }
            XCTAssertEqual(manager.activeWorkspaceID, activeID)
            XCTAssertEqual(manager.activeWorkspace?.repoPaths, activeRoots)
            XCTAssertEqual(manager.activeWorkspace?.composeTabs, activeTabs)
            XCTAssertEqual(manager.activeWorkspace?.activeComposeTabID, activeTabID)

            await siblingGate.release()
            let siblingWorkspace = try await sibling.publishedWorkspace()
            let siblingOutcome = try await siblingToken.join()
            XCTAssertEqual(siblingWorkspace.id, sibling.workspaceID)
            XCTAssertEqual(siblingOutcome.operationID, sibling.operationID)
            XCTAssertEqual(siblingOutcome.disposition, .applied)
            let finalSnapshot = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(finalSnapshot.workspaces.contains { $0.document.workspaceID == failed.workspaceID })
            XCTAssertTrue(finalSnapshot.workspaces.contains { $0.document.workspaceID == sibling.workspaceID })
            XCTAssertNil(manager.pendingPersistentWorkspacePublication(workspaceID: sibling.workspaceID, exactRoot: siblingRoot))
        }

        func testRoutingCreationFailureNeverReportsSuccessOrAdmitsActivation() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let baseline = await runtime.workspaceStore.snapshot()
            let activeID = manager.activeWorkspaceID
            var activationAdmissions: [UUID] = []
            manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting { activationAdmissions.append($0) }
            defer {
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil
                manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting(nil)
            }
            for switchToCreated in [false, true] {
                for openedNewWindow in [false, true] {
                    var workspaceID: UUID?
                    var failure: DomainWorkspaceAuthorityOperationError?
                    manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { id, operationID in
                        workspaceID = id
                        let original = self.creationFailure(operationID: operationID, catalogRevision: baseline.catalogRevision)
                        failure = original
                        throw original
                    }
                    do {
                        _ = try await WindowRoutingService.createWorkspaceForRouting(
                            workspaceManager: manager, name: "Routing Failure", repoPaths: [],
                            windowID: -1401, switchToCreated: switchToCreated, openedNewWindow: openedNewWindow
                        )
                        XCTFail("Failed authority creation must not return status ok, including no-switch")
                    } catch {
                        let original = try XCTUnwrap(failure)
                        let id = try XCTUnwrap(workspaceID)
                        let message = error.localizedDescription
                        XCTAssertTrue(message.contains(original.localizedDescription), message)
                        XCTAssertTrue(message.contains(id.uuidString), message)
                        XCTAssertTrue(message.contains(original.outcome.operationID.uuidString), message)
                        XCTAssertTrue(message.contains("window -1401"), message)
                        XCTAssertTrue(message.contains("Activation was not attempted"), message)
                        XCTAssertEqual(message.contains("No automatic close was performed"), openedNewWindow)
                    }
                }
            }
            XCTAssertTrue(activationAdmissions.isEmpty)
            XCTAssertEqual(manager.activeWorkspaceID, activeID)
            let finalSnapshot = await runtime.workspaceStore.snapshot()
            XCTAssertEqual(finalSnapshot, baseline)
        }

        func testRootlessRoutingNoSwitchAwaitsExactCreationCommit() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let activeID = manager.activeWorkspaceID
            let gate = WorkspaceRootMutationTestGate()
            var workspaceID: UUID?
            var operationID: UUID?
            var returned = false
            manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { id, operation in
                workspaceID = id
                operationID = operation
                await gate.pauseUntilReleased()
            }
            defer {
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil
                Task { await gate.release() }
            }
            let request = Task { @MainActor in
                let receipt = try await WindowRoutingService.createWorkspaceForRouting(
                    workspaceManager: manager, name: "Rootless Routing", repoPaths: [],
                    windowID: -1402, switchToCreated: false, openedNewWindow: true
                )
                returned = true
                return receipt
            }
            await gate.waitUntilPaused()
            let id = try XCTUnwrap(workspaceID)
            XCTAssertFalse(returned)
            let pending = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(pending.workspaces.contains { $0.document.workspaceID == id })
            await gate.release()
            let receipt = try await request.value
            XCTAssertEqual(receipt.workspace.id, id)
            XCTAssertEqual(receipt.operationID, operationID)
            XCTAssertFalse(receipt.workspace.isEphemeral)
            XCTAssertEqual(receipt.workspace.isSavedWorkspace, false)
            XCTAssertEqual(manager.activeWorkspaceID, activeID)
            let committed = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(committed.workspaces.contains { $0.document.workspaceID == id })
        }

        func testCancellingRoutingCreationPreservesSharedCommitWithoutActivation() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "CancelledRoutingCreation")
            let root = WorkspaceRootSetKey(paths: [folder.path])
            let activeID = manager.activeWorkspaceID
            let gate = WorkspaceRootMutationTestGate()
            var workspaceID: UUID?
            var activationAdmissions: [UUID] = []
            manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting { activationAdmissions.append($0) }
            manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { id, _ in
                workspaceID = id
                await gate.pauseUntilReleased()
            }
            defer {
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil
                manager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting(nil)
                Task { await gate.release() }
            }
            let request = Task { @MainActor in
                try await WindowRoutingService.createWorkspaceForRouting(
                    workspaceManager: manager, name: "Cancelled Routing", repoPaths: [folder.path],
                    windowID: -1403, switchToCreated: true, openedNewWindow: true
                )
            }
            await gate.waitUntilPaused()
            let id = try XCTUnwrap(workspaceID)
            let siblingJoin = try XCTUnwrap(manager.pendingPersistentWorkspacePublication(workspaceID: id, exactRoot: root))
            request.cancel()
            do {
                _ = try await request.value
                XCTFail("Cancelled request must not report success")
            } catch {
                let message = error.localizedDescription
                XCTAssertTrue(message.contains(id.uuidString), message)
                XCTAssertTrue(message.contains(siblingJoin.operationID.uuidString), message)
                XCTAssertTrue(message.contains("window -1403"), message)
                XCTAssertTrue(message.contains("may have committed"), message)
                XCTAssertTrue(message.contains("No automatic close was performed"), message)
            }
            XCTAssertNotNil(manager.pendingPersistentWorkspacePublication(workspaceID: id, exactRoot: root))
            let beforeRelease = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(beforeRelease.workspaces.contains { $0.document.workspaceID == id })
            await gate.release()
            let outcome = try await siblingJoin.join()
            XCTAssertEqual(outcome.operationID, siblingJoin.operationID)
            XCTAssertEqual(outcome.disposition, .applied)
            let committed = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(committed.workspaces.contains { $0.document.workspaceID == id })
            XCTAssertTrue(activationAdmissions.isEmpty)
            XCTAssertEqual(manager.activeWorkspaceID, activeID)
        }

        func testRoutingActivationBlockReportsDurableCreationAndWindowIdentity() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let activeID = manager.activeWorkspaceID
            let gate = WorkspaceRootMutationTestGate()
            var workspaceID: UUID?
            var operationID: UUID?
            manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = { id, operation in
                workspaceID = id
                operationID = operation
                await gate.pauseUntilReleased()
            }
            defer {
                manager.isRefreshing = false
                manager.persistentWorkspaceCreationWillExecuteHandlerForTesting = nil
                Task { await gate.release() }
            }
            let request = Task { @MainActor in
                try await WindowRoutingService.createWorkspaceForRouting(
                    workspaceManager: manager, name: "Committed Routing Block", repoPaths: [],
                    windowID: -1404, switchToCreated: true, openedNewWindow: true
                )
            }
            await gate.waitUntilPaused()
            manager.isRefreshing = true
            await gate.release()
            let id = try XCTUnwrap(workspaceID)
            let operation = try XCTUnwrap(operationID)
            do {
                _ = try await request.value
                XCTFail("Blocked activation must not imply a successful loaded scratch window")
            } catch {
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("creation committed"), message)
                XCTAssertTrue(message.contains(id.uuidString), message)
                XCTAssertTrue(message.contains(operation.uuidString), message)
                XCTAssertTrue(message.contains("window -1404"), message)
                XCTAssertTrue(message.contains("refresh is in progress"), message)
                XCTAssertTrue(message.contains("No automatic close was performed"), message)
            }
            let committed = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(committed.workspaces.contains { $0.document.workspaceID == id })
            XCTAssertEqual(manager.activeWorkspaceID, activeID)
        }

        func testRoutingCreationWithoutAuthorityFailsBeforeAppendingLocalModel() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let workspaceIDs = manager.workspaces.map(\.id)
            do {
                _ = try await WindowRoutingService.createWorkspaceForRouting(
                    workspaceManager: manager, name: "No Authority Receipt", repoPaths: [],
                    windowID: -1405, switchToCreated: false, openedNewWindow: true
                )
                XCTFail("A missing expected authority handle cannot mean success")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("authority is unavailable"))
                XCTAssertTrue(error.localizedDescription.contains("window -1405"))
                XCTAssertTrue(error.localizedDescription.contains("No automatic close was performed"))
            }
            XCTAssertEqual(manager.workspaces.map(\.id), workspaceIDs)
        }

        func testRootlessPersistentCreationWaitsForPublicationBeforeActivation() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let gate = WorkspaceRootMutationTestGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                await gate.pauseUntilReleased()
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }

            let workspace = manager.createWorkspace(
                name: "Rootless Pending Publication",
                repoPaths: []
            )
            await gate.waitUntilPaused()
            let switchTask = Task {
                await manager.switchWorkspace(
                    to: workspace,
                    saveState: false,
                    reason: "rootlessPendingPublicationFixture"
                )
            }
            await Task.yield()
            XCTAssertNotEqual(manager.activeWorkspaceID, workspace.id)

            await gate.release()
            let result = await switchTask.value

            XCTAssertEqual(result, .switched)
            XCTAssertEqual(manager.activeWorkspaceID, workspace.id)
            let snapshot = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == workspace.id
            }))
        }

        func testPendingPersistentPublicationCoversEveryRootAndCleansUpAfterJoin() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let firstFolder = try makeFolder(named: "PendingPublicationFirst")
            let secondFolder = try makeFolder(named: "PendingPublicationSecond")
            let gate = WorkspaceRootMutationTestGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                await gate.pauseUntilReleased()
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }

            let workspace = manager.createWorkspace(
                name: "Pending Publication",
                repoPaths: [firstFolder.path, secondFolder.path]
            )
            await gate.waitUntilPaused()
            let firstRoot = WorkspaceRootSetKey(paths: [firstFolder.path])
            let secondRoot = WorkspaceRootSetKey(paths: [secondFolder.path])
            let firstToken = try XCTUnwrap(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: firstRoot
            ))
            let secondToken = try XCTUnwrap(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: secondRoot
            ))

            XCTAssertEqual(firstToken.operationID, secondToken.operationID)
            XCTAssertEqual(firstToken.expectedRoot, firstRoot)
            XCTAssertEqual(secondToken.expectedRoot, secondRoot)
            XCTAssertNil(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: WorkspaceRootSetKey(paths: ["/tmp/not-this-root"])
            ))
            let beforePublication = await runtime.workspaceStore.snapshot()
            XCTAssertFalse(beforePublication.workspaces.contains(where: {
                $0.document.workspaceID == workspace.id
            }))

            let cancelledJoin = Task {
                try await firstToken.join()
            }
            await Task.yield()
            cancelledJoin.cancel()
            do {
                _ = try await cancelledJoin.value
                XCTFail("Expected the individual publication join to be cancelled")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertNotNil(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: firstRoot
            ))

            await gate.release()
            let firstOutcome = try await firstToken.join()
            let secondOutcome = try await secondToken.join()

            XCTAssertEqual(firstOutcome.operationID, firstToken.operationID)
            XCTAssertEqual(firstOutcome.disposition, .applied)
            XCTAssertEqual(secondOutcome, firstOutcome)
            try await waitUntil {
                manager.pendingPersistentWorkspacePublication(
                    workspaceID: workspace.id,
                    exactRoot: firstRoot
                ) == nil && manager.pendingPersistentWorkspacePublication(
                    workspaceID: workspace.id,
                    exactRoot: secondRoot
                ) == nil
            }
        }

        func testPendingPersistentPublicationTokenSurvivesRegistryDropOnWindowClose() async throws {
            let runtime = try await makeDomainRuntime()
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "PendingPublicationWindowClose")
            let gate = WorkspaceRootMutationTestGate()
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { _, _, _ in
                await gate.pauseUntilReleased()
            }

            let workspace = manager.createWorkspace(
                name: "Pending Publication Close",
                repoPaths: [folder.path]
            )
            await gate.waitUntilPaused()
            let root = WorkspaceRootSetKey(paths: [folder.path])
            let token = try XCTUnwrap(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: root
            ))

            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            manager.prepareForWindowClose()
            XCTAssertNil(manager.pendingPersistentWorkspacePublication(
                workspaceID: workspace.id,
                exactRoot: root
            ))

            await gate.release()
            let outcome = try await token.join()
            XCTAssertEqual(outcome.operationID, token.operationID)
            XCTAssertEqual(outcome.disposition, .applied)
            let snapshot = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(snapshot.workspaces.contains(where: {
                $0.document.workspaceID == workspace.id
            }))
        }

        func testActiveMatchedWorkspaceIsSilentNoOp() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "ActiveProject")
            let existing = manager.createWorkspace(
                name: "Active Project",
                repoPaths: [folder.path]
            )
            let initialSwitch = await manager.switchWorkspace(
                to: existing,
                saveState: false,
                reason: "openFolderActiveFixture"
            )
            XCTAssertEqual(initialSwitch, .switched)
            let countBeforeOpen = manager.workspaces.count
            manager.isRefreshing = true
            defer { manager.isRefreshing = false }

            try await manager.openWorkspace(
                fromFolderURL: folder,
                behavior: .createNewWorkspace
            )

            XCTAssertEqual(manager.activeWorkspaceID, existing.id)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen)
            XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
        }

        func testCancelledMatchedSwitchDoesNotCreateReplacement() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "CancelledProject")
            _ = manager.createWorkspace(
                name: "Cancelled Project",
                repoPaths: [folder.path]
            )
            let activeIDBeforeOpen = manager.activeWorkspaceID
            let countBeforeOpen = manager.workspaces.count
            let sessionProvider = StaticWorkspaceSwitchSessionProvider(id: "open-folder-orchestration")
            manager.registerSwitchSessionProvider(sessionProvider)

            let openTask = Task {
                try await manager.openWorkspace(
                    fromFolderURL: folder,
                    behavior: .createNewWorkspace
                )
            }
            let confirmation = try await waitForPendingSwitchConfirmation(in: manager)
            manager.resolveSwitchConfirmation(id: confirmation.id, allow: false)
            do {
                try await openTask.value
                XCTFail("Expected cancelled activation to be observable")
            } catch let WorkspaceOpenError.activationCancelled(workspaceID, creationCommitted, reason) {
                XCTAssertFalse(creationCommitted)
                XCTAssertEqual(workspaceID, manager.workspaces.first(where: {
                    WorkspaceFolderOpenResolver.containsExactRoot(folder.path, in: $0)
                })?.id)
                XCTAssertFalse(reason.isEmpty)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            XCTAssertEqual(manager.activeWorkspaceID, activeIDBeforeOpen)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen)
            XCTAssertNil(manager.pendingSwitchConfirmation)
            XCTAssertNil(manager.pendingWorkspaceSwitchBlockedNotice)
        }

        func testLastRootRemovalExitsToEmptyWindowWithoutCreatingDefaultWorkspace() async throws {
            let runtime = try await makeDomainRuntime()
            let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -1322)
            let manager = makeManager(domainRuntime: runtime)
            await manager.awaitInitialized()
            XCTAssertNil(manager.activeWorkspaceID)
            let folder = try makeFolder(named: "LastRootEmptyExit")
            let workspace = WorkspaceModel(
                name: "Last Root Workspace",
                repoPaths: [folder.path]
            )
            try await createAuthorityWorkspace(workspace, using: client)
            try await waitUntil {
                manager.workspace(withID: workspace.id) != nil
            }
            let projectedWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let initialSwitch = await manager.switchWorkspace(
                to: projectedWorkspace,
                saveState: false,
                reason: "lastRootEmptyExitFixture"
            )
            XCTAssertEqual(initialSwitch, .switched)

            await manager.removeFolder(folder.path, from: projectedWorkspace)

            XCTAssertNil(manager.activeWorkspaceID)
            XCTAssertNil(manager.activeWorkspace)
            let snapshot = await client.snapshot()
            XCTAssertFalse(snapshot.workspaces.contains(where: \.document.metadata.isSystemWorkspace))
        }

        func testBlockedMatchedSwitchDoesNotCreateReplacement() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "BlockedProject")
            _ = manager.createWorkspace(
                name: "Blocked Project",
                repoPaths: [folder.path]
            )
            let activeIDBeforeOpen = manager.activeWorkspaceID
            let countBeforeOpen = manager.workspaces.count
            manager.isRefreshing = true
            defer { manager.isRefreshing = false }

            do {
                try await manager.openWorkspace(
                    fromFolderURL: folder,
                    behavior: .createNewWorkspace
                )
                XCTFail("Expected blocked activation to be observable")
            } catch let WorkspaceOpenError.activationBlocked(workspaceID, creationCommitted, reason) {
                XCTAssertFalse(creationCommitted)
                XCTAssertEqual(workspaceID, manager.workspaces.first(where: {
                    WorkspaceFolderOpenResolver.containsExactRoot(folder.path, in: $0)
                })?.id)
                XCTAssertEqual(reason, "Cannot switch workspaces while refresh is in progress.")
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            XCTAssertEqual(manager.activeWorkspaceID, activeIDBeforeOpen)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen)
            XCTAssertEqual(
                manager.pendingWorkspaceSwitchBlockedNotice?.message,
                "Cannot switch workspaces while refresh is in progress."
            )
        }

        func testRankedDuplicateMatchIsActivatedWithoutCreation() async throws {
            let manager = makeManager()
            await manager.awaitInitialized()
            let folder = try makeFolder(named: "RankedProject")
            let older = try WorkspaceModel(
                id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
                dateModified: Date(timeIntervalSince1970: 20),
                name: "Older Match",
                repoPaths: [folder.path],
                lastUsed: Date(timeIntervalSince1970: 10)
            )
            let newest = try WorkspaceModel(
                id: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")),
                dateModified: Date(timeIntervalSince1970: 10),
                name: "Newest Match",
                repoPaths: [folder.path],
                lastUsed: Date(timeIntervalSince1970: 20)
            )
            manager.workspaces.append(contentsOf: [older, newest])
            let countBeforeOpen = manager.workspaces.count

            try await manager.openWorkspace(
                fromFolderURL: folder,
                behavior: .createNewWorkspace
            )

            XCTAssertEqual(manager.activeWorkspaceID, newest.id)
            XCTAssertEqual(manager.workspaces.count, countBeforeOpen)
        }

        private func waitForPendingSwitchConfirmation(
            in manager: WorkspaceManagerViewModel
        ) async throws -> WorkspaceSwitchConfirmation {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while clock.now < deadline {
                if let confirmation = manager.pendingSwitchConfirmation {
                    return confirmation
                }
                try await clock.sleep(for: .milliseconds(10))
            }
            throw WorkspaceOpenFolderOrchestrationTestError.confirmationTimedOut
        }

        private func waitUntil(
            timeout: Duration = .seconds(2),
            condition: @escaping @MainActor () -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while clock.now < deadline {
                if condition() {
                    return
                }
                try await clock.sleep(for: .milliseconds(10))
            }
            throw WorkspaceOpenFolderOrchestrationTestError.conditionTimedOut
        }

        private func makeFolder(named name: String) throws -> URL {
            let folder = storageRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        private func workspaceID(_ suffix: Int) throws -> UUID {
            try XCTUnwrap(UUID(uuidString: String(
                format: "00000000-0000-0000-0000-%012d",
                suffix
            )))
        }

        private func applyCanonicalProjection(_ snapshot: DomainWorkspaceCatalogSnapshot, to manager: WorkspaceManagerViewModel) throws {
            let workspaces = try snapshot.workspaces.map {
                try JSONDecoder().decode(WorkspaceModel.self, from: $0.document.documentBytes)
            }
            manager.applyDomainWorkspaceProjection(
                workspaces,
                canonicalRepoPathsByWorkspaceID: Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0.repoPaths) }),
                fileURLsByWorkspaceID: Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0.document.fileURL) }),
                revisionsByWorkspaceID: Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0.revisions) }),
                digestsByWorkspaceID: Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0.document.contentDigest) }),
                healthByWorkspaceID: Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, $0.health) }),
                catalogRevision: snapshot.catalogRevision,
                preferredActiveWorkspaceID: manager.activeWorkspaceID,
                publicationSequence: snapshot.publicationSequence
            )
        }

        private func creationFailure(operationID: UUID, catalogRevision: UInt64) -> DomainWorkspaceAuthorityOperationError {
            DomainWorkspaceAuthorityOperationError(outcome: DomainCommandOutcome(
                operationID: operationID,
                disposition: .failed,
                before: nil,
                after: nil,
                catalogRevision: catalogRevision,
                resultingDigest: nil,
                errorCode: .workspaceUnavailable,
                diagnostic: "fixture_creation_unavailable"
            ))
        }

        private func canonicalRootPath(_ folder: URL) throws -> String {
            try XCTUnwrap(
                WorkspaceRootSetKey(paths: [folder.path]).normalizedPaths.first
            ).lowercased()
        }

        private func authorityWorkspaceFileURL(_ workspaceID: UUID) -> URL {
            storageRoot.appendingPathComponent("\(workspaceID.uuidString).json")
        }

        private func resolveOrCreateEnvelope(
            _ workspace: WorkspaceModel,
            canonicalRootPath: String,
            operationID: UUID,
            windowID: Int
        ) throws -> DomainWorkspaceCommandEnvelope {
            let document = try DomainWorkspaceDocument.decode(
                documentBytes: JSONEncoder().encode(workspace),
                fileURL: authorityWorkspaceFileURL(workspace.id)
            )
            return DomainWorkspaceCommandEnvelope(
                operationID: operationID,
                expectedWorkspaceRevision: 0,
                origin: .appPresentation(windowID: windowID),
                command: .resolveOrCreateWorkspaceForExactRoot(
                    document: document,
                    canonicalRootPath: canonicalRootPath
                )
            )
        }

        private func createAuthorityWorkspace(
            _ workspace: WorkspaceModel,
            using client: DomainWorkspaceAuthorityClient
        ) async throws {
            let outcome = try await client.create(
                workspace,
                fileURL: authorityWorkspaceFileURL(workspace.id)
            )
            XCTAssertEqual(outcome.disposition, .applied)
            XCTAssertEqual(outcome.workspace?.document.workspaceID, workspace.id)
        }

        private func saveAuthoritativeWorkspace(
            _ workspace: WorkspaceModel,
            using client: DomainWorkspaceAuthorityClient
        ) async throws {
            let snapshot = await client.snapshot()
            let existing = snapshot.workspaces.first {
                $0.document.workspaceID == workspace.id
            }
            let outcome: DomainCommandOutcome = if let existing {
                try await client.save(
                    workspace,
                    fileURL: existing.document.fileURL,
                    expectedWorkspaceRevision: existing.revisions.workingRevision,
                    expectedContentDigest: existing.document.contentDigest
                )
            } else {
                try await client.create(
                    workspace,
                    fileURL: authorityWorkspaceFileURL(workspace.id)
                )
            }
            guard outcome.disposition == .applied
                || outcome.disposition == .unchanged
                || outcome.disposition == .deduplicated
            else {
                throw DomainWorkspaceAuthorityOperationError(outcome: outcome)
            }
        }

        private func workingJournalURL(workspaceID: UUID) throws -> URL {
            let runtimeState = storageRoot.appendingPathComponent("runtime-state", isDirectory: true)
            guard let enumerator = FileManager.default.enumerator(
                at: runtimeState,
                includingPropertiesForKeys: nil
            ) else {
                throw WorkspaceOpenFolderOrchestrationTestError.journalNotFound
            }
            for case let url as URL in enumerator
                where url.lastPathComponent == "\(workspaceID.uuidString).json"
                && url.deletingLastPathComponent().lastPathComponent == "working-journals"
            {
                return url
            }
            throw WorkspaceOpenFolderOrchestrationTestError.journalNotFound
        }

        private func rewriteOperationResultFields(
            removing fields: [String],
            replacingProvenance: String? = nil,
            operationID: UUID,
            expectedWorkspaceID: UUID,
            from journalURL: URL
        ) throws {
            let data = try Data(contentsOf: journalURL)
            var journal = try XCTUnwrap(
                JSONSerialization.jsonObject(with: data) as? [String: Any]
            )
            var operations = try XCTUnwrap(journal["operations"] as? [[String: Any]])
            let operationIndex = try XCTUnwrap(operations.firstIndex(where: {
                $0["operationID"] as? String == operationID.uuidString
            }))
            XCTAssertEqual(
                operations[operationIndex]["resultingWorkspaceID"] as? String,
                expectedWorkspaceID.uuidString,
                "New operation records must persist the stable result identity"
            )
            for field in fields {
                operations[operationIndex].removeValue(forKey: field)
            }
            if let replacingProvenance {
                operations[operationIndex]["exactRootResolution"] = replacingProvenance
            }
            journal["operations"] = operations
            let updatedData = try JSONSerialization.data(withJSONObject: journal, options: [.sortedKeys])
            try updatedData.write(to: journalURL, options: .atomic)
        }

        private func makeDomainRuntime(
            profileIdentifier: String = "workspace-open-folder-\(UUID().uuidString)"
        ) async throws -> MCPDomainRuntime {
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: profileIdentifier,
                storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
                workspaceStorageDirectory: storageRoot,
                eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            domainRuntimes.append(runtime)
            return runtime
        }

        private func makeManager(
            domainRuntime: MCPDomainRuntime? = nil,
            isolateChatSelection: Bool = false
        ) -> WorkspaceManagerViewModel {
            let composition = WindowStateCompositionFactory.make(
                windowID: -1300 - Int.random(in: 1 ... 99),
                sharedMCPService: MCPService(),
                domainRuntime: domainRuntime
            )
            if isolateChatSelection {
                // Keep workspace chat hydration, but prevent a tab notification from creating
                // a blank chat before the saved catalog has loaded.
                composition.oracleViewModel.disableActiveComposeTabChangedListenerForTesting()
            }
            managers.append(composition.workspaceManager)
            if let domainWorkspacePresentationBridge = composition.domainWorkspacePresentationBridge {
                domainBridges.append(domainWorkspacePresentationBridge)
            }
            return composition.workspaceManager
        }
    }

    private actor WorkspaceRootMutationTestGate {
        private var didPause = false
        private var didRelease = false
        private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var entries = 0

        func pauseUntilReleased() async {
            entries += 1
            didPause = true
            pauseWaiters.forEach { $0.resume() }
            pauseWaiters.removeAll()
            guard !didRelease else { return }
            await withCheckedContinuation { continuation in
                releaseWaiter = continuation
            }
        }

        func waitUntilPaused() async {
            guard !didPause else { return }
            await withCheckedContinuation { continuation in
                pauseWaiters.append(continuation)
            }
        }

        func release() {
            didRelease = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }

        func entryCount() -> Int {
            entries
        }
    }

    private actor TwoPartyAsyncBarrier {
        private var waiter: CheckedContinuation<Void, Never>?

        func arriveAndWait() async {
            if let waiter {
                self.waiter = nil
                waiter.resume()
                return
            }
            await withCheckedContinuation { continuation in
                waiter = continuation
            }
        }
    }

    private enum WorkspaceOpenFolderOrchestrationTestError: Error {
        case confirmationTimedOut
        case conditionTimedOut
        case journalNotFound
    }
#endif
