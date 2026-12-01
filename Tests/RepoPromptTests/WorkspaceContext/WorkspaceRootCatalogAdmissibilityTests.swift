import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptSecureStorage
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

@MainActor
final class WorkspaceRootRetentionTests: XCTestCase {
    func testPresentationDetachDefersOnlyRetainedRootsUntilTheLastExactRelease() async throws {
        let (store, first) = try await fixture()
        let secondPath = try directory()
        let second = try await store.loadRoot(path: secondPath.path)
        let a = try await store.retainRoots(ids: [first, first])
        let b = try await store.retainRoots(ids: [first])
        await store.detachRootPresentations(ids: [first, second.id])
        let retained = await store.rootRefs()
        XCTAssertEqual(retained.map(\.id), [first])
        await store.releaseRootRetention(a)
        await store.releaseRootRetention(a)
        let stillRetained = await store.isRootRetentionCurrent(b)
        XCTAssertTrue(stillRetained)
        await store.releaseRootRetention(b)
        let final = await store.rootRefs()
        XCTAssertTrue(final.isEmpty)
    }

    func testNewLoadCancelsTheOlderDeferredUnloadIntent() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .flightCleanup)
        await flight.load.release()
        let rootID = try await store.loadRoot(path: path).id
        await flight.settlement.waitUntilEntered()

        let lease = try await store.retainRoots(ids: [rootID])
        await store.detachRootPresentations(ids: [rootID])
        let loaded = try await store.loadRoot(path: path)
        XCTAssertEqual(loaded.id, rootID)
        await store.releaseRootRetention(lease)
        let after = await store.rootRefs()
        XCTAssertEqual(after.map(\.id), [rootID])
        await flight.settlement.release()
        var cleanupTasks = flight.cleanupTasks.makeAsyncIterator()
        let cleanup = await cleanupTasks.next()
        await cleanup?.value
    }

    func testFailedAcquisitionDoesNotPartiallyPinLoadedRoots() async throws {
        let (store, rootID) = try await fixture()
        do {
            _ = try await store.retainRoots(ids: [rootID, UUID()])
            XCTFail("Unknown root must refuse the whole acquisition")
        } catch {}
        await store.unloadRoot(id: rootID)
        let final = await store.rootRefs()
        XCTAssertTrue(final.isEmpty)
    }

    func testStaleLifetimeReleaseCannotUnloadReplacement() async throws {
        let (store, rootID) = try await fixture()
        let lease = try await store.retainRoots(ids: [rootID])
        await store.detachRootPresentations(ids: [rootID])
        try await store.replaceRootLifetimeForTesting(rootID: rootID)
        let stale = await store.isRootRetentionCurrent(lease)
        XCTAssertFalse(stale)
        await store.releaseRootRetention(lease)
        let after = await store.rootRefs()
        XCTAssertEqual(after.map(\.id), [rootID])
    }

    func testGitDataRootJoinsInFlightAndLoadedPresentationWithDifferentSettings() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .flightCleanup)
        await flight.settlement.release()
        await store.setRootLoadDidJoinInFlightHandler { _ in await flight.load.release() }

        let presentation = Task {
            try await store.loadRootForPresentation(
                path: path, kind: .workspaceGitData, respectRepoIgnore: false,
                respectCursorignore: false, skipSymlinks: false, enableHierarchicalIgnores: false
            )
        }
        await flight.load.waitUntilEntered()
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true, respectCursorignore: true, globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true, skipSymlinks: true, showEmptyFolders: false
        )
        let joined = try await store.loadOrJoinGitDataRoot(path: path, fileSystemSettings: settings)
        let handoff = try await presentation.value
        XCTAssertEqual(joined.root.id, handoff.root.id)
        await store.releaseRootRetention(joined.retention)
        await store.settleRootPresentation(handoff, attached: true, detachIfUnowned: false)
        var cleanup = flight.cleanupTasks.makeAsyncIterator()
        await cleanup.next()?.value
        let existing = try await store.loadOrJoinGitDataRoot(path: path, fileSystemSettings: settings)
        XCTAssertEqual(existing.root, joined.root)
        await store.releaseRootRetention(existing.retention)
        await store.unloadRoot(id: joined.root.id)
    }

    func testGitDataJoinReclaimsAbandonedPresentationAfterPublication() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .flightCleanup)
        await flight.load.release()
        let window = try await store.loadRootForPresentation(
            path: path, kind: .workspaceGitData, respectRepoIgnore: true,
            respectCursorignore: true, skipSymlinks: true, enableHierarchicalIgnores: true
        )
        await flight.settlement.waitUntilEntered()
        let delivery = InFlightRootLoadGate()
        await store.setRootLoadWillReturnHandlerForTesting { _, _ in await delivery.hold() }
        let settings = GlobalSettingsStore.shared.fileSystemSettingsSnapshot()
        let host = Task { try await store.loadOrJoinGitDataRoot(path: path, fileSystemSettings: settings) }
        await delivery.waitUntilEntered()
        await store.settleRootPresentation(window, attached: false, detachIfUnowned: true)
        let pending = await store.rootRefs()
        let visible = await store.rootRefs(scope: .visibleWorkspacePlusGitData)
        XCTAssertEqual(pending.map(\.id), [window.root.id])
        XCTAssertTrue(visible.isEmpty)

        var cleanup = flight.cleanupTasks.makeAsyncIterator()
        await flight.settlement.release()
        await cleanup.next()?.value
        await delivery.release()
        let joined = try await host.value
        XCTAssertEqual(joined.root.id, window.root.id)
        let visibleAfterDelivery = await store.rootRefs(scope: .visibleWorkspacePlusGitData)
        XCTAssertTrue(visibleAfterDelivery.isEmpty)
        await store.releaseRootRetention(joined.retention)
        let remaining = await store.rootRefs()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCancelledGitDataJoinLeavesWindowLoadRunning() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .flightCleanup)
        let presentation = Task {
            try await store.loadRootForPresentation(
                path: path, kind: .workspaceGitData, respectRepoIgnore: true,
                respectCursorignore: true, skipSymlinks: true, enableHierarchicalIgnores: true
            )
        }
        await flight.load.waitUntilEntered()
        let settings = GlobalSettingsStore.shared.fileSystemSettingsSnapshot()
        let hostFinished = expectation(description: "Git join ends while the window load is held")
        let host = Task {
            defer { hostFinished.fulfill() }
            return try await store.loadOrJoinGitDataRoot(path: path, fileSystemSettings: settings)
        }
        await flight.waiters.waitUntil(owning: 2, shared: 0)
        host.cancel()
        await fulfillment(of: [hostFinished], timeout: 5)
        await flight.load.release()
        do {
            _ = try await host.value
            XCTFail("Git cancellation must complete while the window load is held")
        } catch is CancellationError {}

        let window = try await presentation.value
        await store.settleRootPresentation(window, attached: true, detachIfUnowned: false)
        await flight.settlement.release()
        var cleanup = flight.cleanupTasks.makeAsyncIterator()
        await cleanup.next()?.value
        let visible = await store.rootRefs(scope: .visibleWorkspacePlusGitData)
        XCTAssertEqual(visible.map(\.id), [window.root.id])
        await store.unloadRoot(id: window.root.id)
    }

    func testGitDataRootRejectsInFlightAndLoadedPrimaryRoot() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .flightCleanup)
        await flight.settlement.release()
        await store.setRootLoadDidJoinInFlightHandler { _ in await flight.load.release() }
        let primary = Task { try await store.loadRoot(path: path) }
        await flight.load.waitUntilEntered()
        let settings = GlobalSettingsStore.shared.fileSystemSettingsSnapshot()
        do {
            _ = try await store.loadOrJoinGitDataRoot(path: path, fileSystemSettings: settings)
            XCTFail("An in-flight primary root cannot serve git artifacts")
        } catch let WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentKind(_, existing, requested) {
            XCTAssertEqual(existing, .primaryWorkspace)
            XCTAssertEqual(requested, .workspaceGitData)
        }
        await flight.load.release()
        let root = try await primary.value
        var cleanup = flight.cleanupTasks.makeAsyncIterator()
        await cleanup.next()?.value
        do {
            _ = try await store.loadOrJoinGitDataRoot(path: path, fileSystemSettings: settings)
            XCTFail("A loaded primary root cannot serve git artifacts")
        } catch let WorkspaceFileContextStoreError.rootAlreadyLoadedWithDifferentKind(_, existing, requested) {
            XCTAssertEqual(existing, .primaryWorkspace)
            XCTAssertEqual(requested, .workspaceGitData)
        }
        await store.unloadRoot(id: root.id)
    }

    func testLoadOrJoinPrimaryRootJoinsExistingRootLoadedWithNonDefaultFileSystemSettings() async throws {
        let path = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let nonDefault = FileSystemSettingsSnapshot(
            respectRepoIgnore: false,
            respectCursorignore: false,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: false,
            skipSymlinks: false,
            showEmptyFolders: false
        )
        let defaults = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let loaded = try await store.loadRoot(
            path: path.path,
            kind: .primaryWorkspace,
            fileSystemSettings: nonDefault
        )
        addTeardownBlock { await store.unloadRoot(id: loaded.id) }

        do {
            _ = try await store.loadRoot(path: path.path, kind: .primaryWorkspace, fileSystemSettings: defaults)
            XCTFail("Presentation loadRoot must still reject mismatched RootLoadConfiguration")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(error, .rootAlreadyLoadedWithDifferentConfiguration(loaded.standardizedFullPath))
        }

        let joined = try await store.loadOrJoinPrimaryRoot(path: path.path, fileSystemSettings: defaults)
        XCTAssertEqual(joined.id, loaded.id)
    }

    func testLoadOrJoinPrimaryRootLoadsAbsentRootWithProvidedFileSystemSettings() async throws {
        let path = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let nonDefault = FileSystemSettingsSnapshot(
            respectRepoIgnore: false,
            respectCursorignore: false,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: false,
            skipSymlinks: false,
            showEmptyFolders: false
        )
        let loaded = try await store.loadOrJoinPrimaryRoot(path: path.path, fileSystemSettings: nonDefault)
        addTeardownBlock { await store.unloadRoot(id: loaded.id) }

        let presentationJoin = try await store.loadRoot(
            path: path.path,
            kind: .primaryWorkspace,
            fileSystemSettings: nonDefault
        )
        XCTAssertEqual(presentationJoin.id, loaded.id)
    }

    func testSessionWorktreeOwnershipPreservesTrailingWhitespaceInPhysicalPath() async throws {
        let parent = try directory()
        let path = parent.appendingPathComponent("worktree ", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let physicalPath = StandardizedPath.absolute(path.path)
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let ownerID = UUID()
        addTeardownBlock { await store.releaseSessionWorktreeOwnership(ownerID: ownerID) }

        let preparation = try await store.prepareSessionWorktreeOwnership(
            ownerID: ownerID,
            bindingFingerprint: "whitespace-worktree",
            physicalRootPaths: [physicalPath]
        )

        XCTAssertTrue(physicalPath.hasSuffix(" "))
        XCTAssertEqual(preparation.roots.map(\.standardizedPhysicalPath), [physicalPath])
    }

    func testLoadOrJoinPrimaryRootFailsClosedOnSessionWorktreeAndGitDataKinds() async throws {
        let worktreePath = try directory()
        let gitDataPath = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let worktreeRoot = try await store.loadRoot(path: worktreePath.path, kind: .sessionWorktree)
        let gitDataRoot = try await store.loadRoot(path: gitDataPath.path, kind: .workspaceGitData)
        addTeardownBlock {
            await store.unloadRoots(ids: [worktreeRoot.id, gitDataRoot.id])
        }

        for existing in [worktreeRoot, gitDataRoot] {
            do {
                _ = try await store.loadOrJoinPrimaryRoot(path: existing.fullPath, fileSystemSettings: settings)
                XCTFail("loadOrJoinPrimaryRoot must refuse non-primary root kind \(existing.kind)")
            } catch let error as WorkspaceFileContextStoreError {
                XCTAssertEqual(
                    error,
                    .rootAlreadyLoadedWithDifferentKind(
                        path: existing.standardizedFullPath,
                        existingKind: existing.kind,
                        requestedKind: .primaryWorkspace
                    )
                )
            }
        }
    }

    func testLoadRootAndLoadOrJoinPrimaryRootDistinguishKindConflictsFromConfigurationMismatches() async throws {
        let loadedPath = try directory()
        let inFlightKindPath = try directory()
        let inFlightConfigPath = try directory()
        let inFlightKindCanonical = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(inFlightKindPath.path))
        let inFlightConfigCanonical = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(inFlightConfigPath.path))

        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let nonDefault = FileSystemSettingsSnapshot(
            respectRepoIgnore: false,
            respectCursorignore: false,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: false,
            skipSymlinks: false,
            showEmptyFolders: false
        )
        let defaults = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )

        // 1. Loaded root with different kind (and different settings): kind mismatch wins over config mismatch.
        let loadedWorktree = try await store.loadRoot(
            path: loadedPath.path,
            kind: .sessionWorktree,
            fileSystemSettings: nonDefault
        )
        addTeardownBlock { await store.unloadRoot(id: loadedWorktree.id) }

        do {
            _ = try await store.loadRoot(
                path: loadedPath.path,
                kind: .primaryWorkspace,
                fileSystemSettings: defaults
            )
            XCTFail("loadRoot must report a kind conflict before checking file system settings")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(
                error,
                .rootAlreadyLoadedWithDifferentKind(
                    path: loadedWorktree.standardizedFullPath,
                    existingKind: .sessionWorktree,
                    requestedKind: .primaryWorkspace
                )
            )
            XCTAssertNotNil(error.errorDescription)
        }

        // 2. In-flight root with different kind across both loadOrJoinPrimaryRoot and loadRoot.
        let kindGate = InFlightRootLoadGate()
        let configGate = InFlightRootLoadGate()
        await store.setRootLoadWillStartHandler { startedPath in
            if startedPath == inFlightKindCanonical {
                await kindGate.hold()
            } else if startedPath == inFlightConfigCanonical {
                await configGate.hold()
            }
        }
        addTeardownBlock {
            await store.setRootLoadWillStartHandler(nil)
            await kindGate.release()
            await configGate.release()
        }

        let inFlightKindOwner = Task {
            try await store.loadRoot(
                path: inFlightKindCanonical,
                kind: .sessionWorktree,
                fileSystemSettings: nonDefault
            )
        }
        await kindGate.waitUntilEntered()

        do {
            _ = try await store.loadOrJoinPrimaryRoot(
                path: inFlightKindPath.path,
                fileSystemSettings: defaults
            )
            XCTFail("loadOrJoinPrimaryRoot must reject in-flight non-primary root with kind conflict")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(
                error,
                .rootLoadInFlightWithDifferentKind(
                    path: inFlightKindCanonical,
                    existingKind: .sessionWorktree,
                    requestedKind: .primaryWorkspace
                )
            )
        }

        do {
            _ = try await store.loadRoot(
                path: inFlightKindCanonical,
                kind: .primaryWorkspace,
                fileSystemSettings: defaults
            )
            XCTFail("loadRoot must reject in-flight root with mismatched kind before settings")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(
                error,
                .rootLoadInFlightWithDifferentKind(
                    path: inFlightKindCanonical,
                    existingKind: .sessionWorktree,
                    requestedKind: .primaryWorkspace
                )
            )
        }

        await kindGate.release()
        let settledKindRoot = try await inFlightKindOwner.value
        addTeardownBlock { await store.unloadRoot(id: settledKindRoot.id) }

        // 3. In-flight root with matching kind but different FS settings keeps configuration conflict.
        let inFlightConfigOwner = Task {
            try await store.loadRoot(
                path: inFlightConfigCanonical,
                kind: .primaryWorkspace,
                fileSystemSettings: nonDefault
            )
        }
        await configGate.waitUntilEntered()

        do {
            _ = try await store.loadRoot(
                path: inFlightConfigCanonical,
                kind: .primaryWorkspace,
                fileSystemSettings: defaults
            )
            XCTFail("loadRoot must report configuration conflict when kind matches and settings differ")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(error, .rootLoadInFlightWithDifferentConfiguration(inFlightConfigCanonical))
        }

        await configGate.release()
        let settledConfigRoot = try await inFlightConfigOwner.value
        addTeardownBlock { await store.unloadRoot(id: settledConfigRoot.id) }
    }

    func testLoadOrJoinPrimaryRootPreservesDeferredUnloadOnDetachedRetainedRoot() async throws {
        let (store, rootID) = try await fixture()
        let roots = await store.rootRefs()
        let path = try XCTUnwrap(roots.first?.fullPath)
        let lease = try await store.retainRoots(ids: [rootID])
        await store.detachRootPresentations(ids: [rootID])

        let visibleBefore = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(visibleBefore.isEmpty)

        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: false,
            respectCursorignore: false,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: false,
            skipSymlinks: false,
            showEmptyFolders: false
        )
        let joined = try await store.loadOrJoinPrimaryRoot(path: path, fileSystemSettings: settings)
        XCTAssertEqual(joined.id, rootID)

        let visibleAfterJoin = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(visibleAfterJoin.isEmpty, "Non-presentation join must not reattach a detached root")

        // Candidate discards without retaining; releasing the original lease must still unload cleanly.
        await store.releaseRootRetention(lease)
        let final = await store.rootRefs()
        XCTAssertTrue(final.isEmpty, "Deferred unload must remain intact so discarded candidates cannot leak roots")
    }

    func testLoadOrJoinPrimaryRootNonOwningCancellationDoesNotCancelSharedInFlightLoad() async throws {
        let path = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(path.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let nonDefault = FileSystemSettingsSnapshot(
            respectRepoIgnore: false,
            respectCursorignore: false,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: false,
            skipSymlinks: false,
            showEmptyFolders: false
        )
        let defaults = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let gate = InFlightRootLoadGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalPath else { return }
            await gate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let ownerTask = Task {
            try await store.loadRoot(
                path: path.path,
                kind: .primaryWorkspace,
                fileSystemSettings: nonDefault,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await gate.waitUntilEntered()

        let joiningTask = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: path.path,
                fileSystemSettings: defaults,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 1)

        joiningTask.cancel()
        do {
            _ = try await joiningTask.value
            XCTFail("Cancelling a non-owning joining waiter must throw CancellationError promptly while load is held")
        } catch is CancellationError {
            // Expected: waiter unblocks without cancelling the shared visible root load.
        }

        await gate.release()
        let loaded = try await ownerTask.value
        addTeardownBlock { await store.unloadRoot(id: loaded.id) }
        XCTAssertEqual(loaded.kind, .primaryWorkspace)
        XCTAssertEqual(loaded.standardizedFullPath, canonicalPath)

        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(visibleRoots.map(\.id), [loaded.id])

        let joinedAfterCompletion = try await store.loadOrJoinPrimaryRoot(
            path: path.path,
            fileSystemSettings: defaults,
            cancelUnderlyingLoadOnCallerCancellation: false
        )
        XCTAssertEqual(joinedAfterCompletion.id, loaded.id)
    }

    func testSharedInFlightLoadSurvivesOwningAndPathCancelUntilLastSharedWaiterCancels() async throws {
        actor CancellationAwareFactoryProbe {
            private var entered = false
            private var underlyingCancelled = false
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var cancelWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseContinuation: CheckedContinuation<Void, Error>?

            func enterAndSuspend() async throws {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume() }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if underlyingCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            releaseContinuation = continuation
                        }
                    }
                } onCancel: {
                    Task { await self.markCancelled() }
                }
            }

            private func markCancelled() {
                underlyingCancelled = true
                let waiters = cancelWaiters
                cancelWaiters.removeAll()
                waiters.forEach { $0.resume() }
                releaseContinuation?.resume(throwing: CancellationError())
                releaseContinuation = nil
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { enteredWaiters.append($0) }
            }

            func waitUntilCancelled() async {
                guard !underlyingCancelled else { return }
                await withCheckedContinuation { cancelWaiters.append($0) }
            }

            var isUnderlyingCancelled: Bool {
                underlyingCancelled
            }
        }

        let path = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(path.path))
        let probe = CancellationAwareFactoryProbe()
        let originalHost = WorkspaceFileContextHost.app()
        let host = WorkspaceFileContextHost(
            rootReusableSnapshotCoordinator: originalHost.rootReusableSnapshotCoordinator,
            rootMaterializationHintEvaluator: originalHost.rootMaterializationHintEvaluator,
            rootSeedPlanner: originalHost.rootSeedPlanner,
            workspaceStateAuthority: originalHost.workspaceStateAuthority,
            worktreeSeedGitService: originalHost.worktreeSeedGitService,
            fileSystemFactory: WorkspaceFileSystemServiceFactory { _, _, _, _, _ in
                try await probe.enterAndSuspend()
                throw CancellationError()
            }
        )
        let store = WorkspaceFileContextStore(
            host: host,
            codemapRuntimeProvider: { throw CancellationError() },
            codemapGitEligibilityProbe: .production(),
            nonGitCodeMapsEnabled: false,
            codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
        )
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
        }
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )

        let ownerTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await probe.waitUntilEntered()

        let sharedTask1 = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: canonicalPath,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        let sharedTask2 = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: canonicalPath,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 2)

        let variantPath = if canonicalPath.hasPrefix("/var/") || canonicalPath.hasPrefix("/tmp/") {
            "  /private\(canonicalPath)/  "
        } else {
            "  \(canonicalPath)/  "
        }
        await store.cancelRootLoad(path: variantPath)
        ownerTask.cancel()
        do {
            _ = try await ownerTask.value
            XCTFail("Owning caller must unblock promptly with CancellationError when shared waiters remain")
        } catch is CancellationError {
            // Expected.
        }
        let cancelledWhileTwoSharedWaitersRemain = await probe.isUnderlyingCancelled
        XCTAssertFalse(
            cancelledWhileTwoSharedWaitersRemain,
            "Deferred cancel must not cancel underlying flight while shared waiters remain"
        )

        sharedTask1.cancel()
        do {
            _ = try await sharedTask1.value
            XCTFail("First shared waiter must cancel promptly")
        } catch is CancellationError {
            // Expected.
        }
        let cancelledWhileSecondSharedWaiterRemains = await probe.isUnderlyingCancelled
        XCTAssertFalse(
            cancelledWhileSecondSharedWaiterRemains,
            "Deferred cancel must wait until the final shared waiter leaves"
        )

        sharedTask2.cancel()
        do {
            _ = try await sharedTask2.value
            XCTFail("Last shared waiter must cancel promptly")
        } catch is CancellationError {
            // Expected.
        }
        await probe.waitUntilCancelled()
        let cancelledAfterAllWaitersLeft = await probe.isUnderlyingCancelled
        XCTAssertTrue(
            cancelledAfterAllWaitersLeft,
            "Underlying load must cancel promptly once all waiters have left"
        )
    }

    func testOwningCancellationCompletesSharedInFlightLoadForRemainingSharedWaiter() async throws {
        actor SharedFlightGate {
            private var entered = false
            private var released = false
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func hold() async {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume() }
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { enteredWaiters.append($0) }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }

        let path = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(path.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let gate = SharedFlightGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalPath else { return }
            await gate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let ownerTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await gate.waitUntilEntered()

        let sharedTask = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: canonicalPath,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 1)

        ownerTask.cancel()
        do {
            _ = try await ownerTask.value
            XCTFail("Cancelled owning caller must unblock promptly while shared waiter remains")
        } catch is CancellationError {
            // Expected.
        }

        await gate.release()
        let sharedRoot = try await sharedTask.value
        addTeardownBlock { await store.unloadRoot(id: sharedRoot.id) }
        XCTAssertEqual(sharedRoot.standardizedFullPath, canonicalPath)
    }

    func testLoadFolderCancellationPreservesRetainedRootLifetimeAndUnloadsUnretainedRoot() async throws {
        actor AttachedRootCapture {
            private var captured: (rootID: UUID, lease: WorkspaceFileContextStore.RootRetention)?
            private var waiters: [CheckedContinuation<(rootID: UUID, lease: WorkspaceFileContextStore.RootRetention), Never>] = []

            func record(rootID: UUID, lease: WorkspaceFileContextStore.RootRetention) {
                captured = (rootID, lease)
                let pending = waiters
                waiters.removeAll()
                pending.forEach { $0.resume(returning: (rootID, lease)) }
            }

            func waitForCapture() async -> (rootID: UUID, lease: WorkspaceFileContextStore.RootRetention) {
                if let captured {
                    return captured
                }
                return await withCheckedContinuation { waiters.append($0) }
            }
        }

        let dir = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let filesVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let workspace = WorkspaceModel(name: "LoadFolderRetention", repoPaths: [dir.path])

        let capture = AttachedRootCapture()
        filesVM.setRootLoadDidAttachRootShellHandler { _, rootID in
            if let lease = try? await store.retainRoots(ids: [rootID]) {
                await capture.record(rootID: rootID, lease: lease)
            }
            try? await Task.sleep(for: .seconds(5))
        }
        addTeardownBlock { filesVM.setRootLoadDidAttachRootShellHandler(nil) }

        let loadTask = Task { @MainActor in
            try await filesVM.loadFolder(at: dir, for: workspace, freshStart: false)
        }
        let captured = await capture.waitForCapture()
        loadTask.cancel()
        do {
            try await loadTask.value
            XCTFail("Cancelled loadFolder must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        let rootID = captured.rootID
        let lease = captured.lease
        let isStillCurrent = await store.isRootRetentionCurrent(lease)
        XCTAssertTrue(isStillCurrent, "Cancelled loadFolder must preserve active RootRetention")
        let visibleAfterCancel = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(visibleAfterCancel.isEmpty)
        let allAfterCancel = await store.rootRefs()
        XCTAssertEqual(allAfterCancel.map(\.id), [rootID])

        await store.releaseRootRetention(lease)
        let afterRelease = await store.rootRefs()
        XCTAssertTrue(afterRelease.isEmpty, "Releasing retention after detached cancel must unload cleanly")

        // Without retention, cancelling loadFolder unloads the root immediately.
        let unretainedAttached = expectation(description: "unretained attached root shell")
        filesVM.setRootLoadDidAttachRootShellHandler { _, _ in
            unretainedAttached.fulfill()
            try? await Task.sleep(for: .seconds(5))
        }
        let unretainedTask = Task { @MainActor in
            try await filesVM.loadFolder(at: dir, for: workspace, freshStart: false)
        }
        await fulfillment(of: [unretainedAttached], timeout: 2)
        unretainedTask.cancel()
        do {
            try await unretainedTask.value
            XCTFail("Cancelled unretained loadFolder must throw")
        } catch is CancellationError {
            // Expected.
        }
        let finalRoots = await store.rootRefs()
        XCTAssertTrue(finalRoots.isEmpty, "Unretained cancelled loadFolder must unload the root cleanly")
    }

    func testLoadFolderErrorCleanupNeverDetachesRootOwnedByNewerActiveShell() async throws {
        actor AttachedRootGate {
            private var capturedRootID: UUID?
            private var capturedWaiters: [CheckedContinuation<UUID, Never>] = []
            private var released = false
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func recordAndHold(rootID: UUID) async {
                capturedRootID = rootID
                let waiters = capturedWaiters
                capturedWaiters.removeAll()
                waiters.forEach { $0.resume(returning: rootID) }
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitForCapturedRootID() async -> UUID {
                if let capturedRootID {
                    return capturedRootID
                }
                return await withCheckedContinuation { capturedWaiters.append($0) }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }

        let dir = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let filesVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let workspaceA = WorkspaceModel(name: "LoadFolderOwnerA", repoPaths: [dir.path])
        let workspaceB = WorkspaceModel(name: "LoadFolderOwnerB", repoPaths: [dir.path])

        let gate = AttachedRootGate()
        filesVM.setRootLoadDidAttachRootShellHandler { _, rootID in
            await gate.recordAndHold(rootID: rootID)
        }
        addTeardownBlock {
            await MainActor.run {
                filesVM.setRootLoadDidAttachRootShellHandler(nil)
            }
            await gate.release()
        }

        let loadATask = Task { @MainActor in
            try await filesVM.loadFolder(at: dir, for: workspaceA, freshStart: false)
        }
        let rootID = await gate.waitForCapturedRootID()
        let storedRoots = await store.roots()
        let rootRecord = try XCTUnwrap(storedRoots.first { $0.id == rootID })

        // Supersede Workspace A's presentation and attach the shared root to Workspace B's active shell.
        await filesVM.detachAllRootFolderPresentations()
        let reloadedRecord = try await store.loadRoot(path: rootRecord.fullPath)
        try filesVM.attachRootShell(for: reloadedRecord, workspaceID: workspaceB.id)
        XCTAssertTrue(filesVM.ownsActiveVisibleRootShell(rootID: reloadedRecord.id))

        await gate.release()
        do {
            try await loadATask.value
            XCTFail("Superseded loadFolder must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertTrue(
            filesVM.ownsActiveVisibleRootShell(rootID: reloadedRecord.id),
            "Superseded loadFolder error cleanup must preserve active shell ownership"
        )
        let visibleAfterRelease = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(visibleAfterRelease.map(\.id), [reloadedRecord.id])
        await store.unloadRoot(id: reloadedRecord.id)
    }

    func testRejectedLoadFolderDoesNotCancelIncumbentConflictingInFlightRootLoad() async throws {
        actor IncumbentLoadGate {
            private var entered = false
            private var released = false
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func hold() async {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume() }
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { enteredWaiters.append($0) }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }

        let dir = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(dir.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let filesVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let workspace = WorkspaceModel(name: "RejectedLoadFolder", repoPaths: [dir.path])
        let gate = IncumbentLoadGate()

        await store.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalPath else { return }
            await gate.hold()
        }
        addTeardownBlock {
            await store.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let incumbentTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .sessionWorktree,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await gate.waitUntilEntered()

        do {
            try await filesVM.loadFolder(at: dir, for: workspace, freshStart: false)
            XCTFail("Conflicting loadFolder must report the incumbent root kind")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(
                error,
                .rootLoadInFlightWithDifferentKind(
                    path: canonicalPath,
                    existingKind: .sessionWorktree,
                    requestedKind: .primaryWorkspace
                )
            )
        }

        await gate.release()
        let incumbentRoot = try await incumbentTask.value
        addTeardownBlock { await store.unloadRoot(id: incumbentRoot.id) }
        XCTAssertEqual(incumbentRoot.kind, .sessionWorktree)
        XCTAssertEqual(incumbentRoot.standardizedFullPath, canonicalPath)
    }

    func testCoWaitingOwningCallerSurvivesOtherOwnerCancelRootLoadAndCancelsWhenLastOwnerLeaves() async throws {
        actor GateProbe {
            private var entered = false
            private var released = false
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func hold() async {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume() }
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { enteredWaiters.append($0) }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }

        // Part 1: Co-waiting owning caller completes cleanly when the first owner cancels and calls cancelRootLoad(ownerID:).
        let path1 = try directory()
        let canonicalPath1 = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(path1.path))
        let store1 = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let gate = GateProbe()
        let waiterBarrier1 = RootLoadWaiterBarrier()
        await store1.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalPath1 else { return }
            await gate.hold()
        }
        await store1.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath1 else { return }
            waiterBarrier1.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store1.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store1.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let ownerAID = UUID()
        let ownerBID = UUID()
        let ownerATask = Task {
            try await store1.loadRoot(
                path: canonicalPath1,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true,
                cancellationOwnerID: ownerAID
            )
        }
        await gate.waitUntilEntered()

        let ownerBTask = Task {
            try await store1.loadRoot(
                path: canonicalPath1,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true,
                cancellationOwnerID: ownerBID
            )
        }
        await waiterBarrier1.waitUntil(owning: 2, shared: 0)

        await store1.cancelRootLoad(path: canonicalPath1, ownerID: ownerAID)
        ownerATask.cancel()
        do {
            _ = try await ownerATask.value
            XCTFail("Cancelled ownerA must unblock promptly with CancellationError while ownerB remains")
        } catch is CancellationError {
            // Expected.
        }

        await gate.release()
        let ownerBRoot = try await ownerBTask.value
        addTeardownBlock { await store1.unloadRoot(id: ownerBRoot.id) }
        XCTAssertEqual(ownerBRoot.standardizedFullPath, canonicalPath1)

        // Part 2: Deferred path cancellation cancels the underlying task once the final co-waiting owner also cancels.
        actor FactoryCancelProbe {
            private var entered = false
            private var underlyingCancelled = false
            private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
            private var cancelWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseContinuation: CheckedContinuation<Void, Error>?

            func enterAndSuspend() async throws {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                waiters.forEach { $0.resume() }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if underlyingCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            releaseContinuation = continuation
                        }
                    }
                } onCancel: {
                    Task { await self.markCancelled() }
                }
            }

            private func markCancelled() {
                underlyingCancelled = true
                let waiters = cancelWaiters
                cancelWaiters.removeAll()
                waiters.forEach { $0.resume() }
                releaseContinuation?.resume(throwing: CancellationError())
                releaseContinuation = nil
            }

            func waitUntilEntered() async {
                guard !entered else { return }
                await withCheckedContinuation { enteredWaiters.append($0) }
            }

            func waitUntilCancelled() async {
                guard !underlyingCancelled else { return }
                await withCheckedContinuation { cancelWaiters.append($0) }
            }

            var isUnderlyingCancelled: Bool {
                underlyingCancelled
            }
        }

        let path2 = try directory()
        let canonicalPath2 = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(path2.path))
        let probe = FactoryCancelProbe()
        let originalHost = WorkspaceFileContextHost.app()
        let host = WorkspaceFileContextHost(
            rootReusableSnapshotCoordinator: originalHost.rootReusableSnapshotCoordinator,
            rootMaterializationHintEvaluator: originalHost.rootMaterializationHintEvaluator,
            rootSeedPlanner: originalHost.rootSeedPlanner,
            workspaceStateAuthority: originalHost.workspaceStateAuthority,
            worktreeSeedGitService: originalHost.worktreeSeedGitService,
            fileSystemFactory: WorkspaceFileSystemServiceFactory { _, _, _, _, _ in
                try await probe.enterAndSuspend()
                throw CancellationError()
            }
        )
        let store2 = WorkspaceFileContextStore(
            host: host,
            codemapRuntimeProvider: { throw CancellationError() },
            codemapGitEligibilityProbe: .production(),
            nonGitCodeMapsEnabled: false,
            codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
        )
        let waiterBarrier2 = RootLoadWaiterBarrier()
        await store2.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath2 else { return }
            waiterBarrier2.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store2.setRootLoadWaiterDidEnterHandlerForTesting(nil)
        }

        let cancelOwnerID = UUID()
        let firstOwner = Task {
            try await store2.loadRoot(
                path: canonicalPath2,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true,
                cancellationOwnerID: cancelOwnerID
            )
        }
        await probe.waitUntilEntered()

        let secondOwner = Task {
            try await store2.loadRoot(
                path: canonicalPath2,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await waiterBarrier2.waitUntil(owning: 2, shared: 0)

        await store2.cancelRootLoad(path: canonicalPath2, ownerID: cancelOwnerID)
        firstOwner.cancel()
        do {
            _ = try await firstOwner.value
            XCTFail("Cancelled firstOwner must unblock promptly")
        } catch is CancellationError {
            // Expected.
        }
        let cancelledWhileSecondOwnerRemains = await probe.isUnderlyingCancelled
        XCTAssertFalse(cancelledWhileSecondOwnerRemains)

        secondOwner.cancel()
        do {
            _ = try await secondOwner.value
            XCTFail("Cancelled secondOwner must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        await probe.waitUntilCancelled()
        let cancelledAfterAllOwnersLeft = await probe.isUnderlyingCancelled
        XCTAssertTrue(cancelledAfterAllOwnersLeft)
    }

    func testLateFlightCleanupKeepsSuccessfulCoOwnerVisible() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .flightCleanup)

        let cancelled = Task { try await store.loadRoot(path: path, cancelUnderlyingLoadOnCallerCancellation: true) }
        await flight.load.waitUntilEntered()
        let survivor = Task { try await store.loadRoot(path: path, cancelUnderlyingLoadOnCallerCancellation: true) }
        await flight.waiters.waitUntil(owning: 2, shared: 0)

        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled co-owner must leave the shared flight")
        } catch is CancellationError {}

        await flight.load.release()
        await flight.settlement.waitUntilEntered()
        let root = try await survivor.value
        var cleanupTasks = flight.cleanupTasks.makeAsyncIterator()
        let cleanup = await cleanupTasks.next()
        await flight.settlement.release()
        await cleanup?.value

        let visible = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(visible.map(\.id), [root.id], "Late cleanup must preserve a delivered live presentation")
    }

    func testSharedWaiterCancelledBeforeDeliveryPrunesAlreadySettledRoot() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let flight = await holdRootFlight(store, path: path, at: .sharedDelivery)

        let owner = Task { try await store.loadRoot(path: path, cancelUnderlyingLoadOnCallerCancellation: true) }
        await flight.load.waitUntilEntered()
        let shared = Task { try await store.loadRoot(path: path) }
        await flight.waiters.waitUntil(owning: 1, shared: 1)

        owner.cancel()
        do {
            _ = try await owner.value
            XCTFail("Cancelled owner must leave the shared flight")
        } catch is CancellationError {}

        await flight.load.release()
        await flight.settlement.waitUntilEntered()
        var cleanupTasks = flight.cleanupTasks.makeAsyncIterator()
        let cleanup = await cleanupTasks.next()
        await cleanup?.value
        let rootsBeforeCancellation = await store.rootRefs()
        XCTAssertEqual(rootsBeforeCancellation.count, 1, "Cleanup must leave the committed root for the live waiter")

        shared.cancel()
        do {
            _ = try await shared.value
            XCTFail("Cancelled shared waiter must leave before delivery")
        } catch is CancellationError {}
        await flight.settlement.release()

        let rootsAfterCancellation = await store.rootRefs()
        XCTAssertTrue(rootsAfterCancellation.isEmpty, "A cancelled final waiter must prune its undelivered deferred root")
    }

    func testPresentationAbandonmentPreservesPendingSharedDelivery() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let flight = await holdRootFlight(store, path: path, at: .sharedDelivery)
        let owner = Task {
            try await store.loadRootForPresentation(
                path: path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
        }
        await flight.load.waitUntilEntered()
        let shared = Task {
            try await store.loadOrJoinAndRetainPrimaryRoot(path: path, fileSystemSettings: settings)
        }
        await flight.waiters.waitUntil(owning: 1, shared: 1)

        await flight.load.release()
        await flight.settlement.waitUntilEntered()
        let presentation = try await owner.value
        var cleanupTasks = flight.cleanupTasks.makeAsyncIterator()
        let cleanup = await cleanupTasks.next()
        await cleanup?.value
        await store.settleRootPresentation(presentation, attached: false, detachIfUnowned: true)

        let hidden = await store.rootRefs(scope: .visibleWorkspace)
        let remaining = await store.rootRefs()
        XCTAssertTrue(hidden.isEmpty, "The abandoned presentation must become hidden")
        XCTAssertEqual(remaining.map(\.id), [presentation.root.id], "The pending waiter still owns the exact delivery")

        await flight.settlement.release()
        let retained = try await shared.value
        XCTAssertEqual(retained.root.id, presentation.root.id)
        await store.releaseRootRetention(retained.retention)
        let removed = await store.rootRefs()
        XCTAssertTrue(removed.isEmpty)
    }

    func testFinalAbandonedHandoffSettlesDetachOfAnAttachedSuccessor() async throws {
        let path = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(directory().path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        func loadPresentation() async throws -> WorkspaceFileContextStore.RootPresentationHandoff {
            try await store.loadRootForPresentation(
                path: path,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
        }

        let older = try await loadPresentation()
        let successor = try await loadPresentation()
        XCTAssertEqual(older.root.id, successor.root.id)
        await store.settleRootPresentation(successor, attached: true, detachIfUnowned: false)
        await store.detachRootPresentations(ids: [successor.root.id])

        let visible = await store.rootRefs(scope: .visibleWorkspace)
        let awaitingHandoff = await store.rootRefs()
        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(awaitingHandoff.map(\.id), [older.root.id])
        await store.settleRootPresentation(older, attached: false, detachIfUnowned: true)

        let remaining = await store.rootRefs()
        XCTAssertTrue(remaining.isEmpty)
    }

    private func holdRootFlight(
        _ store: WorkspaceFileContextStore,
        path: String,
        at phase: WorkspaceFileContextStore.RootLoadSettlementPhase
    ) async -> (
        load: InFlightRootLoadGate,
        settlement: InFlightRootLoadGate,
        waiters: RootLoadWaiterBarrier,
        cleanupTasks: AsyncStream<Task<Void, Never>>
    ) {
        let load = InFlightRootLoadGate()
        let settlement = InFlightRootLoadGate()
        let waiters = RootLoadWaiterBarrier()
        let (tasks, cleanup) = AsyncStream<Task<Void, Never>>.makeStream()
        await store.setRootLoadWillStartHandler { startedPath in
            if startedPath == path { await load.hold() }
        }
        await store.setRootLoadSettlementHandlerForTesting { settledPath, currentPhase in
            if settledPath == path, currentPhase == phase { await settlement.hold() }
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            if enteredPath == path { waiters.record(isOwning: isOwning) }
        }
        await store.setRootLoadCleanupTaskDidLaunchHandlerForTesting { cleanup.yield($0) }
        addTeardownBlock {
            cleanup.finish()
            await store.setRootLoadCleanupTaskDidLaunchHandlerForTesting(nil)
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setRootLoadSettlementHandlerForTesting(nil)
            await store.setRootLoadWillStartHandler(nil)
            await load.release()
            await settlement.release()
        }
        return (load, settlement, waiters, tasks)
    }

    func testDepartedPresentationOwnerDefersVisibilityUntilBothReservedConsumersRelease() async throws {
        let dir = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(dir.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let gate = InFlightRootLoadGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalPath else { return }
            await gate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let ownerTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await gate.waitUntilEntered()

        let firstConsumer = Task {
            try await store.loadOrJoinAndRetainPrimaryRoot(path: canonicalPath, fileSystemSettings: settings)
        }
        let secondConsumer = Task {
            try await store.loadOrJoinAndRetainPrimaryRoot(path: canonicalPath, fileSystemSettings: settings)
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 2)

        ownerTask.cancel()
        do {
            _ = try await ownerTask.value
            XCTFail("Cancelled owning caller must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        await gate.release()
        let first = try await firstConsumer.value
        let second = try await secondConsumer.value
        XCTAssertEqual(first.root.id, second.root.id)
        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(visibleRoots.isEmpty, "Departed presentation owner must not leak a visible root")

        await store.releaseRootRetention(first.retention)
        let remainsCurrent = await store.isRootRetentionCurrent(second.retention)
        XCTAssertTrue(remainsCurrent, "An abandoning activation must not revoke another activation's reservation")
        let remainingRoots = await store.rootRefs()
        XCTAssertEqual(remainingRoots.map(\.id), [second.root.id])

        await store.releaseRootRetention(second.retention)
        let finalRoots = await store.rootRefs()
        XCTAssertTrue(finalRoots.isEmpty, "The final reservation must release the deferred root")
    }

    func testPruneUnretainedDeferredRootsUnloadsOnlyUnretainedDeferredRoots() async throws {
        let visiblePath = try directory()
        let retainedPath = try directory()
        let unretainedPath = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)

        let visibleRoot = try await store.loadRoot(path: visiblePath.path)
        let retainedRoot = try await store.loadRoot(path: retainedPath.path)
        let unretainedRoot = try await store.loadRoot(path: unretainedPath.path)
        addTeardownBlock {
            await store.unloadRoots(ids: [visibleRoot.id, retainedRoot.id, unretainedRoot.id])
        }

        let retention = try await store.retainRoots(ids: [retainedRoot.id])
        await store.detachRootPresentations(ids: [retainedRoot.id])

        // Prune must leave visible and retained roots intact.
        await store.pruneUnretainedDeferredRoots(ids: [visibleRoot.id, retainedRoot.id])
        let survivingAfterPrune = await store.rootRefs()
        let survivingIDs = Set(survivingAfterPrune.map(\.id))
        XCTAssertEqual(survivingIDs, Set([visibleRoot.id, retainedRoot.id, unretainedRoot.id]))

        await store.releaseRootRetention(retention)
        let survivingAfterRelease = await store.rootRefs()
        let afterRetentionReleaseIDs = Set(survivingAfterRelease.map(\.id))
        XCTAssertEqual(afterRetentionReleaseIDs, Set([visibleRoot.id, unretainedRoot.id]))
    }

    func testSharedWaiterCancellationAtDeliveryPrunesUnretainedDeferredRoot() async throws {
        let dir = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(dir.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let excludesGate = InFlightRootLoadGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setObserveRepositoryExcludesWillBeginHandlerForTesting { _, startedPath in
            guard startedPath == canonicalPath else { return }
            await excludesGate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setObserveRepositoryExcludesWillBeginHandlerForTesting(nil)
            await excludesGate.release()
        }

        let ownerTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await excludesGate.waitUntilEntered()

        let sharedTask = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: canonicalPath,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 1)

        // Presentation owner departs while observeRepositoryExcludes hold is active.
        ownerTask.cancel()
        do {
            _ = try await ownerTask.value
            XCTFail("Cancelled owner must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Now cancel the shared waiter as well before releasing the excludes gate (double-cancel commit boundary).
        sharedTask.cancel()
        do {
            _ = try await sharedTask.value
            XCTFail("Cancelled shared waiter must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        await excludesGate.release()

        // Ensure cleanup task settles on the store actor, then verify no unretained root remains.
        let sentinelPath = try directory()
        let sentinel = try await store.loadRoot(path: sentinelPath.path)
        addTeardownBlock { await store.unloadRoot(id: sentinel.id) }
        let remaining = await store.rootRefs()
        XCTAssertEqual(remaining.map(\.id), [sentinel.id], "Double-cancelled flight must not leave an unretained root loaded")
    }

    func testConversationOnlyFallbackPrunesUnretainedDeferredRoots() async throws {
        let storageRoot = try directory()
        let rootA = try directory()
        let rootB = storageRoot.appendingPathComponent("second-root")
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        let canonicalA = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(rootA.path))

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "retain-visible-prune-\(UUID().uuidString)",
            storageDirectory: storageRoot.appendingPathComponent("runtime-state", isDirectory: true),
            workspaceStorageDirectory: storageRoot,
            eventDirectory: storageRoot.appendingPathComponent("events", isDirectory: true),
            temporaryDirectory: storageRoot.appendingPathComponent("tmp", isDirectory: true),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock { _ = await runtime.shutdown() }

        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -910)
        let workspace = WorkspaceModel(
            name: "AbandonedAdoption",
            repoPaths: [rootA.path, rootB.path]
        )
        let workspaceURL = storageRoot.appendingPathComponent("workspace.json")
        let created = try await authority.create(workspace, fileURL: workspaceURL)
        XCTAssertTrue(
            created.disposition == .applied
                || created.disposition == .unchanged
                || created.disposition == .deduplicated
        )

        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settingsStore = GlobalSettingsStore.shared
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let settingsLease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: apiSettings))
        addTeardownBlock {
            await MainActor.run { settingsLease.release() }
        }
        let activations = AgentWorkspaceSessionIndexStore()
        activations.receiveWorkspaceSwitchNotification(workspace)
        let activation = try AgentSessionHostWorkspaceActivation(
            windowID: -910,
            authority: authority,
            activations: activations,
            resources: .init(files: store, contexts: runtime.contextStore),
            settings: settingsLease
        )
        addTeardownBlock { await activation.release() }

        // Have a presentation load start for rootA and depart before rootA commits, while activation joins rootA.
        let gate = InFlightRootLoadGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalA else { return }
            await gate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalA else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let snapshot = settingsStore.fileSystemSettingsSnapshot()
        let presentationTask = Task {
            try await store.loadRoot(
                path: canonicalA,
                kind: .primaryWorkspace,
                fileSystemSettings: snapshot,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await gate.waitUntilEntered()

        let retainTask = Task { @MainActor in
            try await activation.prepareVisibleWorkspace(fileSystemSettings: snapshot)
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 1)

        presentationTask.cancel()
        do {
            _ = try await presentationTask.value
            XCTFail("Cancelled presentation load must throw")
        } catch is CancellationError {
            // Expected.
        }

        // The acquisition started with both directories available. Break the second
        // root while the first one is still being delivered to the Agent host.
        try FileManager.default.removeItem(at: rootB)
        try "file".write(to: rootB, atomically: true, encoding: .utf8)
        await gate.release()
        let lease = try await retainTask.value
        XCTAssertFalse(lease.fileAccess.permitsWorkspaceFiles)
        XCTAssertTrue(lease.roots.isEmpty, "A partially acquired workspace grants only conversation access")
        let remainingRoots = await store.rootRefs()
        XCTAssertTrue(remainingRoots.isEmpty, "Conversation-only fallback must release the deferred root")
    }

    func testProvisionalPublicationBeforeObserveRepositoryExcludesRejectsPrematureRetentionAndJoinsActiveFlight() async throws {
        let dir = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(dir.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let excludesGate = InFlightRootLoadGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        let provisionalRootID = ProvisionalRootIDBox()
        await store.setObserveRepositoryExcludesWillBeginHandlerForTesting { rootID, startedPath in
            guard startedPath == canonicalPath else { return }
            provisionalRootID.set(rootID)
            await excludesGate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setObserveRepositoryExcludesWillBeginHandlerForTesting(nil)
            await excludesGate.release()
        }

        let ownerTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await excludesGate.waitUntilEntered()
        let rootID = try XCTUnwrap(provisionalRootID.get())

        // Premature retainRoots must reject while root is unfinalized (before observeRepositoryExcludes completes).
        do {
            _ = try await store.retainRoots(ids: [rootID])
            XCTFail("retainRoots must reject unfinalized root before observeRepositoryExcludes completes")
        } catch let error as WorkspaceFileContextStoreError {
            XCTAssertEqual(error, .rootNotLoaded(rootID))
        }

        // Late joiner must join the active flight rather than taking the existingID shortcut.
        let lateJoinTask = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: canonicalPath,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 1)

        // Presentation owner cancel must not abort the flight while the late joiner awaits it.
        ownerTask.cancel()
        do {
            _ = try await ownerTask.value
            XCTFail("Cancelled owner must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        await excludesGate.release()
        let joinedRoot = try await lateJoinTask.value
        XCTAssertEqual(joinedRoot.id, rootID)

        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(visibleRoots.isEmpty, "Departed presentation owner must leave joined root detached")

        let lease = try await store.retainRoots(ids: [joinedRoot.id])
        await store.releaseRootRetention(lease)
        let finalRoots = await store.rootRefs()
        XCTAssertTrue(finalRoots.isEmpty)
    }

    func testPreloadedRootIsProtectedFromPresentationDetach() async throws {
        let dir = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let filesVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let preloadedRecord = try await store.loadRoot(path: dir.path)
        addTeardownBlock { await store.unloadRoot(id: preloadedRecord.id) }

        filesVM.registerPreloadedWorkspaceRoot(preloadedRecord)
        XCTAssertTrue(filesVM.ownsActiveVisibleRootShell(rootID: preloadedRecord.id))

        await filesVM.detachRootPresentationsIfUnowned(ids: [preloadedRecord.id])
        let visibleAfterDetach = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(visibleAfterDetach.map(\.id), [preloadedRecord.id])
    }

    func testSharedFlightStartedBeforeDepartingPresentationOwnerPreservesDeferredVisibilityAndAutoUnloads() async throws {
        let dir = try directory()
        let canonicalPath = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(dir.path))
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: true,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: true,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let gate = InFlightRootLoadGate()
        let waiterBarrier = RootLoadWaiterBarrier()
        await store.setRootLoadWillStartHandler { startedPath in
            guard startedPath == canonicalPath else { return }
            await gate.hold()
        }
        await store.setRootLoadWaiterDidEnterHandlerForTesting { enteredPath, isOwning in
            guard enteredPath == canonicalPath else { return }
            waiterBarrier.record(isOwning: isOwning)
        }
        addTeardownBlock {
            await store.setRootLoadWaiterDidEnterHandlerForTesting(nil)
            await store.setRootLoadWillStartHandler(nil)
            await gate.release()
        }

        let sharedTask = Task {
            try await store.loadOrJoinPrimaryRoot(
                path: canonicalPath,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: false
            )
        }
        await gate.waitUntilEntered()
        await waiterBarrier.waitUntil(owning: 0, shared: 1)

        let ownerTask = Task {
            try await store.loadRoot(
                path: canonicalPath,
                kind: .primaryWorkspace,
                fileSystemSettings: settings,
                cancelUnderlyingLoadOnCallerCancellation: true
            )
        }
        await waiterBarrier.waitUntil(owning: 1, shared: 1)

        ownerTask.cancel()
        do {
            _ = try await ownerTask.value
            XCTFail("Cancelled presentation owner must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        await gate.release()
        let joinedRoot = try await sharedTask.value

        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(
            visibleRoots.isEmpty,
            "Non-owning loadRoot must not clear deferredRootUnloads after presentation owner departs"
        )

        let lease = try await store.retainRoots(ids: [joinedRoot.id])
        await store.releaseRootRetention(lease)
        let finalRoots = await store.rootRefs()
        XCTAssertTrue(finalRoots.isEmpty, "Root must auto-unload after last retention lease ends")
    }

    func testCanonicalWorkspaceRootPathsAndLoadableMetadataNormalizeWhitespaceTildeSystemAndProbe() async throws {
        let dir = try directory()
        let canonicalDir = try XCTUnwrap(StandardizedPath.canonicalWorkspaceRootPath(dir.path))
        XCTAssertEqual(StandardizedPath.canonicalWorkspaceRootPath("  \(dir.path)/  "), canonicalDir)
        XCTAssertEqual(StandardizedPath.canonicalWorkspaceRootPath("/private/tmp/"), "/tmp")
        if canonicalDir.hasPrefix("/var/") || canonicalDir.hasPrefix("/tmp/") {
            XCTAssertEqual(StandardizedPath.canonicalWorkspaceRootPath("/private\(canonicalDir)/"), canonicalDir)
        }
        XCTAssertNil(StandardizedPath.canonicalWorkspaceRootPath(""))
        XCTAssertNil(StandardizedPath.canonicalWorkspaceRootPath("   "))
        XCTAssertNil(StandardizedPath.canonicalWorkspaceRootPath("file://\(dir.path)"))
        XCTAssertNil(StandardizedPath.canonicalWorkspaceRootPath("\(dir.path)\0bad"))
        XCTAssertEqual(
            StandardizedPath.canonicalWorkspaceRootPaths(["  \(dir.path)/  ", dir.path, "", "file://\(dir.path)"]),
            [canonicalDir]
        )

        let systemMetadata = DomainWorkspaceMetadata(
            workspaceID: UUID(),
            schemaVersion: 1,
            dateModified: Date(),
            lastUsed: Date(),
            name: "Default",
            repoPaths: [dir.path],
            customStoragePath: nil,
            isSystemWorkspace: true,
            isHiddenInMenus: false,
            isEphemeral: false,
            activeContextID: nil,
            contexts: []
        )
        XCTAssertTrue(systemMetadata.loadableRepoPaths.isEmpty)
        XCTAssertTrue(systemMetadata.canonicalLoadableRepoPaths.isEmpty)
        XCTAssertTrue(systemMetadata.canonicalLoadableRepoPathSet.isEmpty)

        let userMetadata = DomainWorkspaceMetadata(
            workspaceID: UUID(),
            schemaVersion: 1,
            dateModified: Date(),
            lastUsed: Date(),
            name: "Synthetic",
            repoPaths: ["  \(dir.path)/  ", dir.path],
            customStoragePath: nil,
            isSystemWorkspace: false,
            isHiddenInMenus: false,
            isEphemeral: false,
            activeContextID: nil,
            contexts: []
        )
        XCTAssertEqual(userMetadata.canonicalLoadableRepoPaths, [canonicalDir])
        XCTAssertEqual(userMetadata.canonicalLoadableRepoPathSet, [canonicalDir])

        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let settings = FileSystemSettingsSnapshot(
            respectRepoIgnore: false,
            respectCursorignore: true,
            globalIgnoreDefaults: "",
            enableHierarchicalIgnores: false,
            skipSymlinks: true,
            showEmptyFolders: false
        )
        let loaded = try await store.loadRoot(path: canonicalDir, kind: .primaryWorkspace, fileSystemSettings: settings)
        addTeardownBlock { await store.unloadRoot(id: loaded.id) }
        let joined = try await store.loadOrJoinPrimaryRoot(path: "  \(dir.path)/  ", fileSystemSettings: settings)
        XCTAssertEqual(joined.id, loaded.id)

        let probeFailure = try await WorkspaceRootDirectoryProbe().run(
            paths: ["  \(dir.path)/  ", "~"],
            attemptID: UUID(),
            checkpoint: nil
        )
        XCTAssertNil(probeFailure)
    }

    func testWorkspaceFilesViewModelSyncsInitialFlagsFromInjectedSettingsStore() throws {
        let dir = try directory()
        let suiteName = "RepoPromptCE.unit-settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: dir.appendingPathComponent("settings.json"))
        )
        settingsStore.setRespectRepoIgnore(false, commit: false)
        settingsStore.setRespectCursorignore(false, commit: false)
        settingsStore.setEnableHierarchicalIgnores(false, commit: false)
        settingsStore.setSkipSymlinks(false, commit: false)

        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let filesVM = WorkspaceFilesViewModel(workspaceFileContextStore: store, settingsStore: settingsStore)
        XCTAssertFalse(filesVM.respectRepoIgnore)
        XCTAssertFalse(filesVM.respectCursorignore)
        XCTAssertFalse(filesVM.enableHierarchicalIgnores)
        XCTAssertFalse(filesVM.skipSymlinks)
    }

    private func fixture() async throws -> (WorkspaceFileContextStore, UUID) {
        let path = try directory()
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let root = try await store.loadRoot(path: path.path)
        addTeardownBlock { await store.unloadRoot(id: root.id) }
        return (store, root.id)
    }

    private func directory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("root-lease-\(UUID())")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return path
    }
}

private actor InFlightRootLoadGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private final class RootLoadWaiterBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var owningCount = 0
    private var sharedCount = 0
    private var waiters: [(owning: Int, shared: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func record(isOwning: Bool) {
        let ready: [CheckedContinuation<Void, Never>]
        lock.lock()
        if isOwning {
            owningCount += 1
        } else {
            sharedCount += 1
        }
        var remaining: [(owning: Int, shared: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var resumed: [CheckedContinuation<Void, Never>] = []
        for entry in waiters {
            if owningCount >= entry.owning, sharedCount >= entry.shared {
                resumed.append(entry.continuation)
            } else {
                remaining.append(entry)
            }
        }
        waiters = remaining
        ready = resumed
        lock.unlock()
        ready.forEach { $0.resume() }
    }

    func waitUntil(owning: Int, shared: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if owningCount >= owning, sharedCount >= shared {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append((owning: owning, shared: shared, continuation: continuation))
                lock.unlock()
            }
        }
    }
}

private final class ProvisionalRootIDBox: @unchecked Sendable {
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

final class WorkspaceRootAvailabilityErrorTaxonomyTests: XCTestCase {
    func testMissingDirectoryThrowsTypedAvailabilityErrorsInsteadOfAmbiguousGitTopology() async throws {
        let dir = try makeTempDir()
        let missingURL = dir.appendingPathComponent("does-not-exist", isDirectory: true)
        let resolvedMissingPath = missingURL.resolvingSymlinksInPath().standardizedFileURL.path

        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(missingURL)
            XCTFail("Missing directory must fail with missingRootDirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .missingRootDirectory(resolvedMissingPath))
            XCTAssertNotNil(error.errorDescription)
        }

        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        do {
            _ = try await store.loadRoot(path: missingURL.path)
            XCTFail("store.loadRoot must propagate missingRootDirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .missingRootDirectory(resolvedMissingPath))
        }

        do {
            _ = try FileSystemService.listDirectoryWithIgnoreDetection(missingURL.path)
            XCTFail("listDirectoryWithIgnoreDetection must fail with missingDirectory")
        } catch let error as DirectoryListingError {
            XCTAssertEqual(error, .missingDirectory(missingURL.path))
            XCTAssertNotNil(error.errorDescription)
        }
    }

    func testRegularFileAndNonDirectoryAncestorThrowNotADirectory() throws {
        let dir = try makeTempDir()
        let fileURL = dir.appendingPathComponent("regular-file.txt", isDirectory: false)
        try Data("hello".utf8).write(to: fileURL)
        let resolvedFilePath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path

        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(fileURL)
            XCTFail("Regular file must fail with notADirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .notADirectory(resolvedFilePath))
        }

        let childThroughFile = fileURL.appendingPathComponent("nested", isDirectory: true)
        let resolvedChildPath = childThroughFile.resolvingSymlinksInPath().standardizedFileURL.path
        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(childThroughFile)
            XCTFail("Path with non-directory component must fail with notADirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .notADirectory(resolvedChildPath))
        }

        do {
            _ = try FileSystemService.listDirectoryWithIgnoreDetection(fileURL.path)
            XCTFail("listDirectoryWithIgnoreDetection on a file must fail with notADirectory")
        } catch let error as DirectoryListingError {
            XCTAssertEqual(error, .notADirectory(fileURL.path))
        }
    }

    func testBrokenSymlinkThrowsMissingRootAndListingErrors() throws {
        let dir = try makeTempDir()
        let missingTarget = dir.appendingPathComponent("missing-target", isDirectory: true)
        let symlinkURL = dir.appendingPathComponent("broken-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: missingTarget)
        let resolvedSymlinkPath = symlinkURL.resolvingSymlinksInPath().standardizedFileURL.path

        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(symlinkURL)
            XCTFail("Broken symlink must fail with missingRootDirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .missingRootDirectory(resolvedSymlinkPath))
        }

        do {
            _ = try FileSystemService.listDirectoryWithIgnoreDetection(symlinkURL.path)
            XCTFail("listDirectoryWithIgnoreDetection on a broken symlink must fail with missingDirectory")
        } catch let error as DirectoryListingError {
            XCTAssertEqual(error, .missingDirectory(symlinkURL.path))
        }
    }

    func testUnreadableDirectoryThrowsUnreadableRootAndAccessDeniedErrors() async throws {
        let dir = try makeTempDir()
        let unreadableURL = dir.appendingPathComponent("unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadableURL, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadableURL.path)
        }
        let resolvedUnreadablePath = unreadableURL.resolvingSymlinksInPath().standardizedFileURL.path

        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(unreadableURL)
            XCTFail("Unreadable directory must fail with unreadableRootDirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .unreadableRootDirectory(resolvedUnreadablePath, posixCode: EACCES))
            XCTAssertNotNil(error.errorDescription)
        }

        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        do {
            _ = try await store.loadRoot(path: unreadableURL.path)
            XCTFail("store.loadRoot must propagate unreadableRootDirectory")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .unreadableRootDirectory(resolvedUnreadablePath, posixCode: EACCES))
        }

        do {
            _ = try FileSystemService.listDirectoryWithIgnoreDetection(unreadableURL.path)
            XCTFail("listDirectoryWithIgnoreDetection on chmod 000 dir must fail with accessDenied")
        } catch let error as DirectoryListingError {
            XCTAssertEqual(error, .accessDenied(unreadableURL.path))
            XCTAssertNotNil(error.errorDescription)
        }
    }

    func testMalformedGitDirectoryContinuesToThrowAmbiguousGitTopology() throws {
        let dir = try makeTempDir()
        let malformedGitURL = dir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: malformedGitURL, withIntermediateDirectories: false)

        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(dir)
            XCTFail("Malformed .git directory must continue to throw ambiguousGitTopology")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .ambiguousGitTopology)
        }

        let fileGitDir = try makeTempDir()
        let malformedGitFileURL = fileGitDir.appendingPathComponent(".git", isDirectory: false)
        try Data("not-a-gitdir-pointer\n".utf8).write(to: malformedGitFileURL)

        do {
            _ = try IgnoreRulePolicy.resolvingLoadedRoot(fileGitDir)
            XCTFail("Malformed .git file must continue to throw ambiguousGitTopology")
        } catch let error as IgnoreRulePolicyResolutionError {
            XCTAssertEqual(error, .ambiguousGitTopology)
        }
    }

    func testRootAvailabilityErrorClassifiesPosixFailureCodes() {
        let samplePath = "/tmp/sample-root"
        XCTAssertEqual(
            IgnoreRulePolicy.rootAvailabilityError(for: samplePath, posixCode: ENOENT),
            .missingRootDirectory(samplePath)
        )
        XCTAssertEqual(
            IgnoreRulePolicy.rootAvailabilityError(for: samplePath, posixCode: ENOTDIR),
            .notADirectory(samplePath)
        )
        XCTAssertEqual(
            IgnoreRulePolicy.rootAvailabilityError(for: samplePath, posixCode: EACCES),
            .unreadableRootDirectory(samplePath, posixCode: EACCES)
        )
        XCTAssertEqual(
            IgnoreRulePolicy.rootAvailabilityError(for: samplePath, posixCode: EPERM),
            .unreadableRootDirectory(samplePath, posixCode: EPERM)
        )
    }

    private func makeTempDir() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("root-availability-\(UUID())")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return path
    }
}

final class WorkspaceContextCompositionTests: XCTestCase {
    func testAppHostsPreserveProcessWideHelperIdentities() {
        let first = WorkspaceFileContextHost.app()
        let second = WorkspaceFileContextHost.app()
        XCTAssertTrue(first.rootReusableSnapshotCoordinator === second.rootReusableSnapshotCoordinator)
        XCTAssertTrue(first.rootMaterializationHintEvaluator === second.rootMaterializationHintEvaluator)
        XCTAssertTrue(first.rootSeedPlanner === second.rootSeedPlanner)
        XCTAssertTrue(first.workspaceStateAuthority === second.workspaceStateAuthority)
        XCTAssertTrue(first.rootReusableSnapshotCoordinator === WorkspaceRootReusableSnapshotCoordinator.shared)
        XCTAssertTrue(first.rootMaterializationHintEvaluator === WorkspaceRootMaterializationHintEvaluator.shared)
        XCTAssertTrue(first.rootSeedPlanner === WorkspaceRootSeedPlanner.shared)
    }

    func testClientPreservesConcreteGitProcessErrorClassification() {
        let client: any WorkspaceGitClient = GitService()
        XCTAssertTrue(client.isGitProcessError(GitService.GitError(message: "probe failed")))
        XCTAssertFalse(client.isGitProcessError(CancellationError()))
        XCTAssertFalse(client.isGitProcessError(POSIXError(.EACCES)))
        XCTAssertFalse(client.isGitProcessError(NSError(domain: "GitService.GitError", code: 1)))
    }

    func testRequiredHostDoesNotBypassRefusingFileSystemFactory() async throws {
        let root = try makeTestDirectory(name: #function)
        let original = WorkspaceFileContextHost.app()
        let paths = CodemapLockedValues<String>()
        let host = WorkspaceFileContextHost(
            rootReusableSnapshotCoordinator: original.rootReusableSnapshotCoordinator,
            rootMaterializationHintEvaluator: original.rootMaterializationHintEvaluator,
            rootSeedPlanner: original.rootSeedPlanner,
            workspaceStateAuthority: original.workspaceStateAuthority,
            worktreeSeedGitService: original.worktreeSeedGitService,
            fileSystemFactory: WorkspaceFileSystemServiceFactory { path, _, _, _, _ in
                paths.append(path)
                throw NSError(domain: "WorkspaceContextCompositionTests.refused", code: 1)
            }
        )
        let store = WorkspaceFileContextStore(
            host: host,
            codemapRuntimeProvider: { throw CancellationError() },
            codemapGitEligibilityProbe: .production(),
            nonGitCodeMapsEnabled: false
        )
        do {
            _ = try await store.loadRoot(path: root.path)
            XCTFail("Host refusal must not fall back to a concrete filesystem constructor")
        } catch {
            XCTAssertEqual((error as NSError).domain, "WorkspaceContextCompositionTests.refused")
        }
        XCTAssertEqual(paths.values, [root.path])
        let roots = await store.roots()
        XCTAssertTrue(roots.isEmpty)
    }

    #if DEBUG
        func testEveryNeutralPreparationReasonReachesOriginalAppReasonCounter() {
            let recorder = WorktreeStartupPreparationInstrumentation.Recorder(preparationID: UUID())
            let neutral: any WorkspacePreparationRecording = recorder
            for reason in WorkspacePreparationReason.allCases {
                neutral.recordPreparationReason(reason)
            }
            let snapshot = recorder.snapshot()
            XCTAssertEqual(WorkspacePreparationReason.allCases.count, snapshot.reasons.count)
            for reason in WorkspacePreparationReason.allCases {
                let appReason = WorktreeStartupPreparationInstrumentation.Reason(rawValue: reason.rawValue)
                XCTAssertNotNil(appReason)
                if let appReason { XCTAssertEqual(snapshot.reasons[appReason], 1, reason.rawValue) }
            }
        }

        func testReplaySignpostToggleUsesHostPreferenceCallback() {
            let originalHooks = FileSystemRuntimeHooks.current
            defer { FileSystemRuntimeHooks.install(originalHooks) }
            FileSystemRuntimeHooks.install(FileSystemRuntimeHooks(
                preferenceEnabled: { $0 == "enableRepoFileReplaySignposts" }
            ))
            XCTAssertTrue(RepoFileReplayPerf.isEnabled)
            FileSystemRuntimeHooks.install(FileSystemRuntimeHooks())
            XCTAssertFalse(RepoFileReplayPerf.isEnabled)
        }
    #endif
}

final class WorkspaceCodemapStructureQueryExecutorTests: XCTestCase {
    @MainActor
    func testEmptyRequestedFilesStopBeforeGraphButEmptySelectionContinuesWithoutPresentation() async throws {
        let store = WorkspaceFileContextStore()
        let executor = WorkspaceCodemapStructureQueryExecutor(store: store)
        let request = WorkspaceCodemapStructureRequest(
            direction: nil, maximumDepth: 1, includesSignatures: false, size: .medium,
            budget: WorkspaceCodemapGraphQueryBudget(
                maximumTokenCount: 6000, maximumNodeCount: 120, maximumEdgeCount: 1000,
                maximumGraphByteCount: 100_000, graphEvidenceTokenCount: 1500, renderTokenCount: 4500
            )
        )
        let phases = CodemapLockedValues<WorkspaceCodemapStructureExecutionPhase>()
        let starts = CodemapLockedValues<Bool>()
        let missing = try await executor.execute(
            files: [], request: request, includePathNotFoundIssue: true, rootScope: .allLoaded,
            boundLogicalNames: [:], presentationWillStart: { starts.append(true) }, phaseDidChange: { phases.append($0) }
        )
        guard case .noRequestedFiles = missing else { return XCTFail("Requested empty inputs must report no files") }
        XCTAssertTrue(phases.values.isEmpty)
        let selection = try await executor.execute(
            files: [], request: request, includePathNotFoundIssue: false, rootScope: .allLoaded,
            boundLogicalNames: [:], presentationWillStart: { starts.append(true) }, phaseDidChange: { phases.append($0) }
        )
        guard case let .completed(_, presentation, _) = selection else { return XCTFail("Empty selection must execute") }
        XCTAssertNil(presentation)
        XCTAssertTrue(starts.values.isEmpty)
        XCTAssertEqual(phases.values, [.graphSnapshot, .graphTraversal, .graphRevalidation, .assembly])
    }
}

final class WorkspaceRootCatalogAdmissibilityTests: XCTestCase {
    func testCatalogAdmissionPrecedesSearchAdmissionOnlyAfterCatalogCompletion() {
        let workspaceID = UUID()
        let diagnostics = WorkspaceCatalogDiagnostics(
            generation: 1,
            rootScope: .visibleWorkspace,
            rootCount: 1,
            folderCount: 0,
            fileCount: 0
        )
        let cases: [(WorkspaceSearchReadinessState, Bool, Bool)] = [
            (.idle, false, false),
            (.activating(workspaceID: workspaceID, generation: 1), false, false),
            (.loadingCatalog(
                workspaceID: workspaceID,
                generation: 1,
                loadedRootCount: 0,
                expectedRootCount: 1,
                failures: []
            ), false, false),
            (.buildingIndexes(
                workspaceID: workspaceID,
                generation: 1,
                catalogGeneration: 1,
                failures: []
            ), true, false),
            (.ready(
                workspaceID: workspaceID,
                generation: 1,
                catalogGeneration: 1,
                indexedGeneration: 1,
                diagnostics: diagnostics
            ), true, true),
            (.degraded(
                workspaceID: workspaceID,
                generation: 1,
                catalogGeneration: 1,
                indexedGeneration: nil,
                failures: [],
                diagnostics: diagnostics
            ), true, true),
            (.degraded(
                workspaceID: workspaceID,
                generation: 1,
                catalogGeneration: nil,
                indexedGeneration: nil,
                failures: [],
                diagnostics: nil
            ), false, true)
        ]

        for (state, expectedCatalog, expectedSearch) in cases {
            XCTAssertEqual(state.isRootCatalogAdmissible, expectedCatalog, "state: \(state)")
            XCTAssertEqual(state.isSearchAdmissible, expectedSearch, "state: \(state)")
        }
    }
}

#if DEBUG
    final class WorkspaceStartupPolicyTests: XCTestCase {
        func testStandaloneAdmissionFollowsPolicyWithOrWithoutRecorder() async throws {
            let originalRecorder = WorkspaceContextStartupInstrumentation.currentRecorder()
            defer { WorkspaceContextStartupInstrumentation.install(originalRecorder) }
            let fixture = try ReviewGitRepositoryFixture(name: #function)
            defer { fixture.cleanup() }

            let enabled = WorktreeStartupFeatureFlags(
                observeDiffSeededWorktreeStartup: true,
                serveDiffSeededWorktreeStartup: true
            )
            let disabled = WorktreeStartupFeatureFlags(
                observeDiffSeededWorktreeStartup: false,
                serveDiffSeededWorktreeStartup: false
            )
            let cases: [(name: String, recorderPresent: Bool, policy: WorktreeStartupFeatureFlags?, admitted: Bool)] = [
                ("default-absent", false, nil, true),
                ("default-present", true, nil, true),
                ("enabled-absent", false, enabled, true),
                ("enabled-present", true, enabled, true),
                ("disabled-absent", false, disabled, false),
                ("disabled-present", true, disabled, false)
            ]

            for testCase in cases {
                WorkspaceContextStartupInstrumentation.install(
                    testCase.recorderPresent ? AppWorkspaceStartupEventRecorder() : nil
                )
                XCTAssertEqual(
                    WorkspaceContextStartupInstrumentation.currentRecorder() != nil,
                    testCase.recorderPresent,
                    testCase.name
                )
                let rootURL = try fixture.makeRepository(
                    named: testCase.name,
                    files: ["Source.swift": "struct PolicyFixture {}\n"]
                )
                let store = if let policy = testCase.policy {
                    WorkspaceFileContextStore(
                        startupFeatureFlags: policy,
                        codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
                    )
                } else {
                    WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
                }
                let root = try await store.loadRoot(path: rootURL.path, kind: .sessionWorktree)
                let result = await store.automaticReusableSnapshotAdmissionResultForTesting(rootID: root.id)
                if testCase.admitted {
                    guard case .some(.admitted) = result else {
                        XCTFail("\(testCase.name): expected admitted automatic observation, got \(String(describing: result))")
                        continue
                    }
                } else {
                    XCTAssertNil(result, "\(testCase.name): disabled policy must skip automatic admission")
                }
                await store.unloadRoot(id: root.id)
            }
        }
    }
#endif

final class WorkspaceContextRootSnapshotTests: XCTestCase {
    func testSnapshotIsSendableRootScopedAndFencedByRootChanges() async throws {
        let firstURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let secondURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: firstURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondURL, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: firstURL)
            try? FileManager.default.removeItem(at: secondURL)
        }

        let store = WorkspaceFileContextStore()
        let first = try await store.loadRoot(path: firstURL.path)
        let firstSnapshot = await store.rootContextSnapshot(scope: .visibleWorkspace)
        let captured = try XCTUnwrap(firstSnapshot)
        assertSendable(captured)
        XCTAssertEqual(captured.rootRefs.map(\.id), [first.id])
        let capturedIsCurrent = await store.isRootContextSnapshotCurrent(captured)
        XCTAssertTrue(capturedIsCurrent)

        let second = try await store.loadRoot(path: secondURL.path)
        let secondSnapshot = await store.rootContextSnapshot(scope: .visibleWorkspace)
        let updated = try XCTUnwrap(secondSnapshot)
        XCTAssertEqual(Set(updated.rootRefs.map(\.id)), Set([first.id, second.id]))
        XCTAssertEqual(captured.rootRefs.map(\.id), [first.id])
        let oldIsCurrent = await store.isRootContextSnapshotCurrent(captured)
        let updatedIsCurrent = await store.isRootContextSnapshotCurrent(updated)
        XCTAssertFalse(oldIsCurrent)
        XCTAssertTrue(updatedIsCurrent)

        await store.unloadRoot(id: second.id)
        let unloadedIsCurrent = await store.isRootContextSnapshotCurrent(updated)
        XCTAssertFalse(unloadedIsCurrent)
    }

    private func assertSendable(_: some Sendable) {}

    func testPrimaryUnloadAndReloadRevokesDetachedSnapshotLifetime() async throws {
        let url = try makeRoot(fileName: "First.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WorkspaceFileContextStore()
        let first = try await store.loadRoot(path: url.path)
        let snapshotValue = await store.rootContextSnapshot()
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertTrue(snapshot.lifetimeIsCurrent())
        await store.unloadRoot(id: first.id)
        XCTAssertFalse(snapshot.lifetimeIsCurrent())
        let reloaded = try await store.loadRoot(path: url.path)
        XCTAssertNotEqual(first.id, reloaded.id)
        XCTAssertFalse(snapshot.lifetimeIsCurrent())
        let reloadedValue = await store.rootContextSnapshot()
        XCTAssertTrue(try XCTUnwrap(reloadedValue).lifetimeIsCurrent())
    }

    func testStoreTeardownRevokesDetachedSnapshotLifetime() async throws {
        let url = try makeRoot(fileName: "Teardown.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        var store: WorkspaceFileContextStore? = WorkspaceFileContextStore(
            codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
        )
        weak var weakStore = store
        do {
            let (cleanupTasks, continuation) = AsyncStream<Task<Void, Never>>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )
            defer { continuation.finish() }
            await store?.setRootLoadCleanupTaskDidLaunchHandlerForTesting { continuation.yield($0) }
            _ = try await store?.loadRoot(path: url.path)
            var iterator = cleanupTasks.makeAsyncIterator()
            let cleanupValue = await iterator.next()
            let cleanupTask = try XCTUnwrap(cleanupValue)
            // loadRoot returns independently of its cleanup's temporary strong actor reference.
            await cleanupTask.value
            await store?.setRootLoadCleanupTaskDidLaunchHandlerForTesting(nil)
        }
        let snapshotValue = await store?.rootContextSnapshot()
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertTrue(snapshot.lifetimeIsCurrent())

        store = nil
        XCTAssertNil(weakStore)
        XCTAssertFalse(snapshot.lifetimeIsCurrent())
        XCTAssertEqual(snapshot.catalog.files.map(\.name), ["Teardown.swift"])
    }

    func testUnrelatedSessionWorktreeChurnDoesNotRevokePrimarySnapshot() async throws {
        let primaryURL = try makeRoot(fileName: "Primary.swift")
        let sessionURL = try makeRoot(fileName: "Session.swift")
        defer {
            try? FileManager.default.removeItem(at: primaryURL)
            try? FileManager.default.removeItem(at: sessionURL)
        }
        let store = WorkspaceFileContextStore()
        _ = try await store.loadRoot(path: primaryURL.path)
        let snapshotValue = await store.rootContextSnapshot(scope: .visibleWorkspace)
        let snapshot = try XCTUnwrap(snapshotValue)
        let session = try await store.loadRoot(path: sessionURL.path, kind: .sessionWorktree)
        XCTAssertTrue(snapshot.lifetimeIsCurrent())
        await store.unloadRoot(id: session.id)
        XCTAssertTrue(snapshot.lifetimeIsCurrent())
    }

    func testReplacingCapturedRootLifetimeRevokesDetachedSnapshot() async throws {
        let url = try makeRoot(fileName: "Replacement.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: url.path)
        let snapshotValue = await store.rootContextSnapshot()
        let snapshot = try XCTUnwrap(snapshotValue)
        try await store.replaceRootLifetimeForTesting(rootID: root.id)
        XCTAssertFalse(snapshot.lifetimeIsCurrent())
    }

    func testColdRootCaptureProvidesCompleteCatalogRead() async throws {
        let url = try makeRoot(fileName: "Cold.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: url.path)
        let snapshotValue = await store.rootContextSnapshot()
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertEqual(snapshot.catalog.roots.map(\.id), [root.id])
        XCTAssertEqual(snapshot.catalog.files.map(\.name), ["Cold.swift"])
        XCTAssertEqual(snapshot.catalog.rootPathIndexes.map(\.identity.rootID), [root.id])
    }

    func testEvictedCatalogShardIsRebuiltBeforeCapture() async throws {
        let url = try makeRoot(fileName: "Evicted.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: url.path)
        let initialValue = await store.rootContextSnapshot()
        _ = try XCTUnwrap(initialValue)
        await store.evictPublishedRootCatalogShardForTesting(rootID: root.id)
        let snapshotValue = await store.rootContextSnapshot()
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertEqual(snapshot.catalog.files.map(\.name), ["Evicted.swift"])
        XCTAssertEqual(snapshot.catalog.rootPathIndexes[0].identity.topologyGeneration, snapshot.roots[0].catalogGeneration)
    }

    func testGenerationAdvanceRetagsCatalogAndPreservesOldRead() async throws {
        let url = try makeRoot(fileName: "Generation.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: url.path)
        let oldValue = await store.rootContextSnapshot()
        let old = try XCTUnwrap(oldValue)
        await store.advanceRootCatalogGenerationWithoutRetagForTesting(rootID: root.id)
        let currentValue = await store.rootContextSnapshot()
        let current = try XCTUnwrap(currentValue)
        XCTAssertEqual(current.roots[0].catalogGeneration, old.roots[0].catalogGeneration + 1)
        XCTAssertEqual(current.catalog.rootPathIndexes[0].identity.topologyGeneration, current.roots[0].catalogGeneration)
        XCTAssertEqual(old.catalog.rootPathIndexes[0].identity.topologyGeneration, old.roots[0].catalogGeneration)
        XCTAssertEqual(old.catalog.files.map(\.name), ["Generation.swift"])
        let oldIsCurrent = await store.isRootContextSnapshotCurrent(old)
        XCTAssertFalse(oldIsCurrent)
    }

    func testRetagFailureAtRetentionBoundaryFallsBackToCompleteImmutableCatalog() async throws {
        let url = try makeRoot(fileName: "Fallback.swift")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WorkspaceFileContextStore()
        let root = try await store.loadRoot(path: url.path)
        let oldValue = await store.rootContextSnapshot()
        let old = try XCTUnwrap(oldValue)
        var heldSnapshots = [old]
        for _ in 1 ..< 8 {
            await store.advanceRootCatalogGenerationWithoutRetagForTesting(rootID: root.id)
            let heldValue = await store.rootContextSnapshot()
            try heldSnapshots.append(XCTUnwrap(heldValue))
        }
        await store.advanceRootCatalogGenerationWithoutRetagForTesting(rootID: root.id)
        let before = await store.storeWorkDiagnosticsSnapshot()
        let fallbackValue = await store.rootContextSnapshot()
        let fallback = try XCTUnwrap(fallbackValue)
        let after = await store.storeWorkDiagnosticsSnapshot()
        XCTAssertEqual(heldSnapshots.count, 8)
        XCTAssertGreaterThan(after.rootCatalogShards.totalBackstopCount, before.rootCatalogShards.totalBackstopCount)
        XCTAssertEqual(fallback.catalog.files.map(\.name), ["Fallback.swift"])
        XCTAssertEqual(fallback.catalog.rootPathIndexes[0].identity.topologyGeneration, fallback.roots[0].catalogGeneration)
        XCTAssertEqual(old.catalog.files.map(\.name), ["Fallback.swift"])
        XCTAssertTrue(fallback.lifetimeIsCurrent())
    }

    private func makeRoot(fileName: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "struct SnapshotFixture {}\n".write(to: url.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
        return url
    }
}

final class WorkspaceRootCatalogRetentionTests: XCTestCase {
    func testDetachedRootLeavesVisibleCatalogsWithoutRevokingItsExactSessionLookup() async throws {
        let fixture = try await makeFixture(rootCount: 1)
        let store = fixture.store
        let root = fixture.roots[0]
        let reference = WorkspaceRootRef(id: root.id, name: root.name, fullPath: root.fullPath)
        let exact: WorkspaceLookupRootScope = .validatedSessionBoundWorkspace(
            canonicalRoots: [reference], physicalRoots: [], includesGitData: false
        )
        let visibleScopes: [WorkspaceLookupRootScope] = [.visibleWorkspace, .visibleWorkspacePlusGitData]
        for scope in visibleScopes {
            let snapshot = await store.searchCatalogSnapshot(rootScope: scope)
            XCTAssertEqual(snapshot.files.map(\.name), ["Root0.swift"])
        }
        let lease = try await store.retainRoots(ids: [root.id])
        await store.detachRootPresentations(ids: [root.id])
        for scope in visibleScopes {
            let snapshot = await store.searchCatalogSnapshot(rootScope: scope)
            XCTAssertTrue(snapshot.files.isEmpty)
        }
        let retained = await store.searchCatalogSnapshot(rootScope: exact)
        XCTAssertEqual(retained.files.map(\.name), ["Root0.swift"])
        let returned = try await store.loadRoot(path: root.fullPath)
        XCTAssertEqual(returned.id, root.id)
        for scope in visibleScopes {
            let snapshot = await store.searchCatalogSnapshot(rootScope: scope)
            XCTAssertEqual(snapshot.files.map(\.name), ["Root0.swift"])
        }
        await store.unloadRoot(id: root.id)
        let leaseIsCurrent = await store.isRootRetentionCurrent(lease)
        XCTAssertFalse(leaseIsCurrent, "Authoritative root removal must revoke even a retained lifetime")
        await store.releaseRootRetention(lease)
    }

    func testModificationOnlyScopeCachePinsAreReclaimedBeforeBackstop() async throws {
        try await assertCachePinReclamation(externalReaderCount: 0)
    }

    func testCachePinsAreReclaimedWithoutRevokingExternalSnapshots() async throws {
        try await assertCachePinReclamation(externalReaderCount: 4)
    }

    func testExternalReadersStillEnforceCapAndPublicationRecoversAfterRelease() async throws {
        let fixture = try await makeFixture(rootCount: 1)
        var held: [WorkspaceContextRootSnapshot] = []
        var fileBuffers: [UInt] = []
        var entryBuffers: [UInt] = []
        var modificationDates: [Date?] = []
        for sequence in 1 ... 8 {
            try await modifyRoot(fixture, sequence: sequence)
            let value = await fixture.store.rootContextSnapshot()
            let snapshot = try XCTUnwrap(value)
            held.append(snapshot)
            fileBuffers.append(bufferIdentity(snapshot.catalog.files))
            entryBuffers.append(bufferIdentity(snapshot.catalog.entries))
            modificationDates.append(snapshot.catalog.files[0].modificationDate)
        }
        let before = try await rootDiagnostics(fixture)
        XCTAssertEqual(before.liveTopologyGenerations.count, 8)
        try await modifyRoot(fixture, sequence: 9)
        let blocked = try await rootDiagnostics(fixture)
        XCTAssertGreaterThan(blocked.backstopCount, before.backstopCount)
        XCTAssertNil(blocked.publishedTopologyGeneration)
        XCTAssertTrue(blocked.deltaStateDirty)
        for (index, snapshot) in held.enumerated() {
            XCTAssertEqual(snapshot.catalog.files.map(\.name), ["Root0.swift"])
            XCTAssertEqual(snapshot.catalog.files[0].modificationDate, modificationDates[index])
            XCTAssertEqual(bufferIdentity(snapshot.catalog.files), fileBuffers[index])
            XCTAssertEqual(bufferIdentity(snapshot.catalog.entries), entryBuffers[index])
            XCTAssertTrue(snapshot.lifetimeIsCurrent())
        }
        held.removeAll()
        let recoveredValue = await fixture.store.rootContextSnapshot()
        let recovered = try XCTUnwrap(recoveredValue)
        let currentFiles = await fixture.store.files(inRoot: fixture.roots[0].id)
        XCTAssertEqual(recovered.catalog.files, currentFiles)
        let after = try await rootDiagnostics(fixture)
        XCTAssertNotNil(after.publishedTopologyGeneration)
        XCTAssertFalse(after.deltaStateDirty)
    }

    func testCurrentShardCacheEntrySurvivesRepeatedAdmissionFailures() async throws {
        let fixture = try await makeFixture()
        let scopes = cachedScopes(fixture)
        let held = try await populateScopeCache(fixture, scopes: scopes, externalReaderCount: 8)
        let before = try await rootDiagnostics(fixture)
        XCTAssertEqual(before.liveTopologyGenerations.count, 8)

        // Promotion cannot publish while all eight records-only shards have external readers.
        // Unlike a patch failure, promotion leaves the current publication installed.
        _ = await fixture.store.searchCatalogSnapshot(rootScope: .visibleWorkspace)
        let first = await fixture.store.storeWorkDiagnosticsSnapshot()
        let firstCacheCount = await fixture.store.searchCatalogSnapshotCacheCountForTesting()
        XCTAssertEqual(firstCacheCount, 1, "Only the cache entry leasing the current publication should survive")
        let firstReclaims = first.invalidations.filter { $0.reasons.contains("shard_retention_reclaim") }
        XCTAssertEqual(firstReclaims.count, 1)
        let firstReclaim = try XCTUnwrap(firstReclaims.first)
        XCTAssertEqual(firstReclaim.evictedScopes.count, 7)

        for _ in 0 ..< 3 {
            _ = await fixture.store.searchCatalogSnapshot(rootScope: .visibleWorkspace)
        }
        let afterAttempts = await fixture.store.storeWorkDiagnosticsSnapshot()
        let cacheCount = await fixture.store.searchCatalogSnapshotCacheCountForTesting()
        XCTAssertEqual(cacheCount, firstCacheCount)
        XCTAssertEqual(
            afterAttempts.invalidations.count(where: { $0.reasons.contains("shard_retention_reclaim") }),
            firstReclaims.count,
            "Genuine reader pressure must not repeatedly evict the current-shard cache entry"
        )
        let current = await fixture.store.searchCatalogSnapshot(rootScope: scopes[7], requirement: .recordsOnly)
        let afterRead = await fixture.store.storeWorkDiagnosticsSnapshot()
        XCTAssertEqual(afterRead.catalogRebuild.rebuildCount, afterAttempts.catalogRebuild.rebuildCount)
        XCTAssertEqual(bufferIdentity(current.files), bufferIdentity(held[7].files))
        XCTAssertEqual(bufferIdentity(current.entries), bufferIdentity(held[7].entries))
        let root = try await rootDiagnostics(fixture)
        XCTAssertNotNil(root.publishedTopologyGeneration)
        XCTAssertGreaterThan(root.backstopCount, before.backstopCount)
        withExtendedLifetime(held) {}
    }

    private func assertCachePinReclamation(externalReaderCount: Int) async throws {
        let fixture = try await makeFixture()
        let siblingScope = WorkspaceLookupRootScope.sessionBoundWorkspace(
            canonicalRootPaths: [fixture.urls[1].path], physicalRootPaths: []
        )
        let sibling = await fixture.store.searchCatalogSnapshot(rootScope: siblingScope, requirement: .recordsOnly)
        let siblingBefore = try await rootDiagnostics(fixture, index: 1)
        let scopes = cachedScopes(fixture)
        let held = try await populateScopeCache(
            fixture, scopes: scopes, externalReaderCount: externalReaderCount
        )
        let before = try await rootDiagnostics(fixture)
        XCTAssertEqual(before.liveTopologyGenerations.count, 8)
        let externalBuffers = held.map { bufferIdentity($0.files) }
        let externalDates = held.map { snapshot in
            snapshot.files.first { $0.rootID == fixture.roots[0].id }?.modificationDate
        }
        let firstGeneration = await fixture.store.catalogGeneration(rootScope: scopes[0])
        try await modifyRoot(fixture, sequence: 9)
        let after = try await rootDiagnostics(fixture)
        XCTAssertEqual(after.backstopCount, before.backstopCount)
        XCTAssertNotNil(after.publishedTopologyGeneration)
        XCTAssertFalse(after.deltaStateDirty)
        XCTAssertEqual(after.patchCount, before.patchCount + 1)
        XCTAssertEqual(after.lastAppliedIndexGeneration, try XCTUnwrap(before.lastAppliedIndexGeneration) + 1)
        XCTAssertLessThan(after.liveTopologyGenerations.count, 8)
        let cacheCount = await fixture.store.searchCatalogSnapshotCacheCountForTesting()
        XCTAssertEqual(cacheCount, 2, "Keep the sibling-only scope and the previous current-shard scope")

        let first = await fixture.store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsOnly)
        let firstWork = await fixture.store.storeWorkDiagnosticsSnapshot()
        let second = await fixture.store.searchCatalogSnapshot(rootScope: .visibleWorkspace, requirement: .recordsOnly)
        let secondWork = await fixture.store.storeWorkDiagnosticsSnapshot()
        XCTAssertEqual(bufferIdentity(first.files), bufferIdentity(second.files))
        XCTAssertEqual(bufferIdentity(first.entries), bufferIdentity(second.entries))
        XCTAssertEqual(firstWork.catalogRebuild.rebuildCount, secondWork.catalogRebuild.rebuildCount)
        let currentFiles = await fixture.store.files(inRoot: fixture.roots[0].id)
        let currentFile = try XCTUnwrap(currentFiles.first)
        XCTAssertEqual(first.files.first { $0.rootID == fixture.roots[0].id }, currentFile)

        let rebuilt = await fixture.store.searchCatalogSnapshot(rootScope: scopes[0], requirement: .recordsOnly)
        XCTAssertEqual(rebuilt.generation, firstGeneration, "Reclaim does not manufacture a new authority generation")
        XCTAssertEqual(rebuilt.files.first { $0.rootID == fixture.roots[0].id }, currentFile)
        let siblingAgain = await fixture.store.searchCatalogSnapshot(rootScope: siblingScope, requirement: .recordsOnly)
        XCTAssertEqual(bufferIdentity(sibling.files), bufferIdentity(siblingAgain.files))
        let siblingAfter = try await rootDiagnostics(fixture, index: 1)
        XCTAssertEqual(siblingAfter.buildCount, siblingBefore.buildCount)
        for (index, snapshot) in held.enumerated() {
            XCTAssertEqual(snapshot.files.first { $0.rootID == fixture.roots[0].id }?.modificationDate, externalDates[index])
            XCTAssertEqual(bufferIdentity(snapshot.files), externalBuffers[index])
        }
        withExtendedLifetime(held) {}
    }

    private struct Fixture {
        let store: WorkspaceFileContextStore
        let urls: [URL]
        let roots: [WorkspaceRootRecord]
    }

    private func makeFixture(rootCount: Int = 4) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        var urls: [URL] = []
        var roots: [WorkspaceRootRecord] = []
        addTeardownBlock {
            for root in await store.roots() {
                await store.unloadRoot(id: root.id)
            }
            try? FileManager.default.removeItem(at: directory)
        }
        for index in 0 ..< rootCount {
            let url = directory.appendingPathComponent("root-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try "struct Root\(index) {}\n".write(
                to: url.appendingPathComponent("Root\(index).swift"), atomically: true, encoding: .utf8
            )
            urls.append(url)
            let root = try await store.loadRoot(path: url.path)
            roots.append(root)
        }
        return Fixture(store: store, urls: urls, roots: roots)
    }

    private func cachedScopes(_ fixture: Fixture) -> [WorkspaceLookupRootScope] {
        (0 ..< 8).map { subset in
            var paths: Set<String> = [fixture.urls[0].path]
            for index in 1 ... 3 where subset & (1 << (index - 1)) != 0 {
                paths.insert(fixture.urls[index].path)
            }
            return .sessionBoundWorkspace(canonicalRootPaths: paths, physicalRootPaths: [])
        }
    }

    private func populateScopeCache(
        _ fixture: Fixture,
        scopes: [WorkspaceLookupRootScope],
        externalReaderCount: Int
    ) async throws -> [WorkspaceSearchCatalogSnapshot] {
        var held: [WorkspaceSearchCatalogSnapshot] = []
        for (index, scope) in scopes.enumerated() {
            let generation = await fixture.store.catalogGeneration(rootScope: scope)
            try await modifyRoot(fixture, sequence: index + 1)
            let afterGeneration = await fixture.store.catalogGeneration(rootScope: scope)
            XCTAssertEqual(afterGeneration, generation, "Modification-only events leave scope tokens valid")
            let snapshot = await fixture.store.searchCatalogSnapshot(rootScope: scope, requirement: .recordsOnly)
            XCTAssertEqual(snapshot.generation, generation)
            if index < externalReaderCount {
                held.append(snapshot)
            }
        }
        return held
    }

    private func modifyRoot(_ fixture: Fixture, sequence: Int) async throws {
        let date = modificationDate(sequence)
        try FileManager.default.setAttributes(
            [.modificationDate: date], ofItemAtPath: fixture.urls[0].appendingPathComponent("Root0.swift").path
        )
        await fixture.store.replayObservedFileSystemDeltas(
            rootID: fixture.roots[0].id, deltas: [.fileModified("Root0.swift", date)]
        )
    }

    private func rootDiagnostics(
        _ fixture: Fixture,
        index: Int = 0
    ) async throws -> WorkspaceFileContextStore.RootCatalogShardGenerationDebugSnapshot {
        let work = await fixture.store.storeWorkDiagnosticsSnapshot()
        return try XCTUnwrap(work.rootCatalogShards.roots.first { $0.rootID == fixture.roots[index].id })
    }

    private func modificationDate(_ sequence: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(1_800_000_000 + sequence))
    }

    private func bufferIdentity(_ values: [some Any]) -> UInt {
        values.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { UInt(bitPattern: $0) } ?? 0
        }
    }
}

#if DEBUG
    final class WorkspaceRootCatalogDeltaTests: XCTestCase {
        func testSmallCanonicalMixedBatchMatchesAuthority() async throws {
            var fixture = CatalogDeltaFixture(fileCount: 12)
            let old = fixture.authoritative()
            let recordsOnly = fixture.authoritative(requiresPathIndexes: false)
            let snapshot = try await WorkspaceRootSeedTestSupport.snapshot(paths: old.entries.map { ($0.standardizedRelativePath, "100644") })
            let projectedIndex = try XCTUnwrap(WorkspaceSearchRootPathIndex(
                identity: WorkspaceSearchRootPathIndexIdentity(rootID: old.root.id, lifetimeID: old.lifetimeID, topologyGeneration: old.topologyGeneration),
                root: old.root, projectedSnapshot: snapshot,
                changedRelativeFilePaths: [], tombstonedBaseRelativeFilePaths: [], entries: old.entries
            ))
            let projected = WorkspaceFileContextStore.RootCatalogShardComparisonView(
                lifetimeID: old.lifetimeID, topologyGeneration: old.topologyGeneration, root: old.root,
                files: old.files, folders: old.folders, entries: old.entries,
                projectionFiles: old.projectionFiles, projectionLanguages: old.projectionLanguages,
                projectionFileIndexByID: old.projectionFileIndexByID,
                pathSearchIndex: projectedIndex, appliedIndexGeneration: old.appliedIndexGeneration
            )
            let heldBytes = old.files.map(catalogFileBytes)
            let first = fixture.addFile(number: 100, name: "Added.swift")
            let second = fixture.addFile(number: 101, name: "Added.md")
            let ancestor = try XCTUnwrap(fixture.folders[fixture.parentID])
            let add = fixture.event(upsertedFiles: [first, second], upsertedFolders: [ancestor, ancestor])
            let candidate = try XCTUnwrap(fixture.patch(old, event: add))
            XCTAssertEqual(candidate.logicalMutationCount, 2, "Byte-identical ancestors do not consume budget")
            XCTAssertEqual(candidate.changedFileIDs, [first.id, second.id])
            assertCatalogParity(candidate.shard, fixture.authoritative(generation: 1))
            let projectedCandidate = try XCTUnwrap(fixture.patch(projected, event: add))
            XCTAssertEqual(projectedCandidate.shard.pathSearchIndex?.buildKind, .projectedReuse)
            assertCatalogParity(projectedCandidate.shard, fixture.authoritative(generation: 1))
            let recordsOnlyCandidate = try XCTUnwrap(fixture.patch(recordsOnly, event: add))
            XCTAssertNil(recordsOnlyCandidate.shard.pathSearchIndex)
            assertCatalogParity(recordsOnlyCandidate.shard, fixture.authoritative(generation: 1, requiresPathIndexes: false))
            XCTAssertEqual(old.files.map(catalogFileBytes), heldBytes)

            let removed = try XCTUnwrap(fixture.files[CatalogDeltaFixture.id(1000)])
            fixture.removeFile(removed)
            let replacement = fixture.addFile(number: 102, name: removed.name)
            let next = fixture.event(generation: 2, upsertedFiles: [replacement], removedFileIDs: [removed.id])
            let replaced = try XCTUnwrap(fixture.patch(candidate.shard, event: next))
            XCTAssertEqual(replaced.changedFileIDs, [removed.id, replacement.id])
            assertCatalogParity(replaced.shard, fixture.authoritative(generation: 2))

            let newParent = fixture.addFolder(number: 30, name: "Nested")
            let nested = fixture.addFile(number: 300, name: "Nested.swift", parentID: newParent.id)
            let nestedEvent = fixture.event(generation: 3, upsertedFiles: [nested], upsertedFolders: [newParent, ancestor, ancestor])
            let nestedResult = try XCTUnwrap(fixture.patch(replaced.shard, event: nestedEvent))
            XCTAssertEqual(nestedResult.logicalMutationCount, 2)
            assertCatalogParity(nestedResult.shard, fixture.authoritative(generation: 3))

            // Production cap remains one: a real multi-record publication must still rebuild,
            // advance once, complete before replay returns, and leave the other root untouched.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let a = directory.appendingPathComponent("a")
            let b = directory.appendingPathComponent("b")
            try FileManager.default.createDirectory(at: a.appendingPathComponent("Sources"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
            try "value".write(to: a.appendingPathComponent("Sources/Old.swift"), atomically: false, encoding: .utf8)
            try "other".write(to: b.appendingPathComponent("Other.md"), atomically: false, encoding: .utf8)
            let store = WorkspaceFileContextStore(enableCatalogShardShadowValidation: false, codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
            addTeardownBlock {
                for root in await store.roots() {
                    await store.unloadRoot(id: root.id)
                }
                try? FileManager.default.removeItem(at: directory)
            }
            let rootA = try await store.loadRoot(path: a.path)
            let rootB = try await store.loadRoot(path: b.path)
            _ = await store.rootContextSnapshot()
            let before = await store.storeWorkDiagnosticsSnapshot()
            let beforeA = try XCTUnwrap(before.rootCatalogShards.roots.first { $0.rootID == rootA.id })
            let beforeB = try XCTUnwrap(before.rootCatalogShards.roots.first { $0.rootID == rootB.id })
            let otherValue = await store.rootCatalogShardComparisonViewForTesting(rootID: rootB.id)
            let other = try XCTUnwrap(otherValue)
            let stream = await store.appliedIndexEvents()
            var iterator = stream.makeAsyncIterator()
            try FileManager.default.createDirectory(at: a.appendingPathComponent("Sources/Nested"), withIntermediateDirectories: true)
            for name in ["Nested/One.swift", "Two.md"] {
                try "added".write(to: a.appendingPathComponent("Sources/" + name), atomically: false, encoding: .utf8)
            }
            let attached = try await store.attachPublisherIngressWithoutStartingWatcherForTesting(rootID: rootA.id)
            XCTAssertTrue(attached)
            let ingressBefore = await store.publisherIngressDebugSnapshotForTesting(rootID: rootA.id)
            try await store.publishSyntheticFileSystemDeltasForTesting(
                rootID: rootA.id, deltas: [.fileAdded("Sources/Nested/One.swift"), .fileAdded("Sources/Two.md")]
            )
            let accepted = await store.publisherIngressDebugSnapshotForTesting(rootID: rootA.id)
            XCTAssertGreaterThan(accepted.acceptedServicePublicationSequence, ingressBefore.acceptedServicePublicationSequence)
            await store.waitUntilPublisherIngressAppliedForTesting(
                rootID: rootA.id, servicePublicationSequence: accepted.acceptedServicePublicationSequence
            )
            let completed = await store.publisherIngressDebugSnapshotForTesting(rootID: rootA.id)
            XCTAssertEqual(completed.appliedServicePublicationSequence, completed.acceptedServicePublicationSequence)
            XCTAssertEqual(completed.acceptedAppliedSequenceGap, 0)
            XCTAssertEqual(completed.outstandingPublicationCount, 0)
            let appliedValue = await iterator.next()
            let applied = try XCTUnwrap(appliedValue)
            XCTAssertEqual(applied.rootID, rootA.id)
            XCTAssertEqual(applied.upsertedFiles.count, 2)
            XCTAssertGreaterThan(
                applied.upsertedFolders.count,
                Set(applied.upsertedFolders.map(\.id)).count,
                "Keep subscriber identity-reconciliation payload unchanged"
            )
            let after = await store.storeWorkDiagnosticsSnapshot()
            let afterA = try XCTUnwrap(after.rootCatalogShards.roots.first { $0.rootID == rootA.id })
            let afterB = try XCTUnwrap(after.rootCatalogShards.roots.first { $0.rootID == rootB.id })
            XCTAssertEqual(afterA.patchCount, beforeA.patchCount)
            XCTAssertEqual(afterA.authoritativeRebuildCount, beforeA.authoritativeRebuildCount + 1)
            XCTAssertEqual(afterA.fallbackReasonCounts[.patchThresholdExceeded, default: 0], beforeA.fallbackReasonCounts[.patchThresholdExceeded, default: 0] + 1)
            XCTAssertEqual(afterA.fallbackReasonCounts[.patchApplicationBackstop, default: 0], beforeA.fallbackReasonCounts[.patchApplicationBackstop, default: 0])
            XCTAssertEqual(afterA.lastAppliedIndexGeneration, applied.generation)
            XCTAssertEqual(applied.generation, try XCTUnwrap(beforeA.lastAppliedIndexGeneration) + 1)
            XCTAssertEqual(afterB.patchCount, beforeB.patchCount)
            XCTAssertEqual(afterB.authoritativeRebuildCount, beforeB.authoritativeRebuildCount)
            let otherAfterValue = await store.rootCatalogShardComparisonViewForTesting(rootID: rootB.id)
            try assertCatalogParity(XCTUnwrap(otherAfterValue), other)
        }

        func testUnicodeIdentityAndOrderingMatchAuthoritativeBytes() throws {
            var fixture = CatalogDeltaFixture(fileCount: 9)
            let old = fixture.authoritative()
            let names = ["caf\u{00E9}.swift", "cafe\u{0301}.md", "\u{212A}.swift", "K.md", "\u{0315}\u{0300}.txt"]
            let additions = names.enumerated().map { fixture.addFile(number: 100 + $0.offset, name: $0.element) }
            let result = try XCTUnwrap(fixture.patch(old, event: fixture.event(upsertedFiles: additions)))
            assertCatalogParity(result.shard, fixture.authoritative(generation: 1))
            XCTAssertEqual(result.changedFileIDs, Set(additions.map(\.id)))

            let unicodeFolders = ["\u{212A}elvin", "Latin"].enumerated().map {
                fixture.addFolder(number: 30 + $0.offset, name: $0.element)
            }
            let folderResult = try XCTUnwrap(fixture.patch(result.shard, event: fixture.event(generation: 2, upsertedFolders: unicodeFolders)))
            assertCatalogParity(folderResult.shard, fixture.authoritative(generation: 2))

            let original = additions[0]
            let contradictory = WorkspaceFileRecord(
                id: original.id, rootID: original.rootID, name: "cafe\u{0301}.swift",
                relativePath: original.relativePath, fullPath: original.fullPath,
                parentFolderID: original.parentFolderID, modificationDate: original.modificationDate
            )
            XCTAssertNil(
                fixture.patch(old, event: fixture.event(upsertedFiles: [original, contradictory])),
                "Canonical String equality must not admit conflicting source bytes"
            )
            // A true canonical alias in another ID cannot displace a still-authoritative record.
            let alias = fixture.addFile(number: 200, name: "cafe\u{0301}.swift")
            XCTAssertNil(fixture.patch(result.shard, event: fixture.event(upsertedFiles: [alias])))
        }

        func testUnsafeOrOversizedBatchKeepsAuthoritativeFallback() async throws {
            var fixture = CatalogDeltaFixture(fileCount: 3)
            let old = fixture.authoritative()
            let added = fixture.addFile(number: 100, name: "new.swift")
            let missingParent = WorkspaceFileRecord(
                id: added.id, rootID: added.rootID, name: added.name,
                relativePath: added.relativePath, fullPath: added.fullPath,
                parentFolderID: CatalogDeltaFixture.id(999), modificationDate: nil
            )
            fixture.files[added.id] = missingParent
            XCTAssertNil(fixture.patch(old, event: fixture.event(upsertedFiles: [missingParent])))
            fixture.files[added.id] = added
            XCTAssertNil(fixture.patch(old, event: fixture.event(upsertedFiles: [added], removedFileIDs: [added.id])))
            XCTAssertNil(fixture.patch(old, event: fixture.event(modifiedFileIDs: [added.id])), "A modification must have an old row")
            XCTAssertNil(fixture.patch(old, event: fixture.event(removedFileIDs: [CatalogDeltaFixture.id(999)])))
            let parent = try XCTUnwrap(fixture.folders.removeValue(forKey: fixture.parentID))
            fixture.folderIDsByPath.removeValue(forKey: parent.standardizedRelativePath)
            XCTAssertNil(
                fixture.patch(old, event: fixture.event(removedFolderIDs: [parent.id])),
                "Retained children of removed parents require authoritative fallback"
            )

            let rejected: [(String, (inout CatalogDeltaFixture) throws -> WorkspaceAppliedIndexBatchEvent)] = [
                ("unreported new ancestor", { value in
                    let folder = value.addFolder(number: 30, name: "New")
                    let file = value.addFile(number: 100, name: "New.swift", parentID: folder.id)
                    return value.event(upsertedFiles: [file])
                }),
                ("live removed file", { value in
                    value.event(removedFileIDs: [CatalogDeltaFixture.id(1000)])
                }),
                ("live removed folder", { value in
                    value.event(removedFolderIDs: [value.parentID])
                }),
                ("missing removed path", { value in
                    value.event(removedFilePaths: ["Sources/missing.swift"])
                }),
                ("root removal by path", { value in
                    value.event(removedFolderPaths: [""])
                }),
                ("root removal by ID", { value in
                    value.event(removedFolderIDs: [value.root.id])
                }),
                ("managed-only upsert", { value in
                    let file = value.addFile(number: 100, name: "Managed.swift")
                    value.managedOnlyFileIDs.insert(file.id)
                    return value.event(upsertedFiles: [file])
                }),
                ("wrong path owner", { value in
                    let file = value.addFile(number: 100, name: "Wrong.swift")
                    value.fileIDsByPath[file.standardizedRelativePath] = CatalogDeltaFixture.id(999)
                    return value.event(upsertedFiles: [file])
                }),
                ("folder path change", { value in
                    let folder = try XCTUnwrap(value.folders[value.parentID])
                    let moved = WorkspaceFolderRecord(
                        id: folder.id, rootID: folder.rootID, name: "Moved",
                        relativePath: "Moved", fullPath: value.root.fullPath + "/Moved",
                        parentFolderID: folder.parentFolderID
                    )
                    value.folders[folder.id] = moved
                    value.folderIDsByPath.removeValue(forKey: folder.standardizedRelativePath)
                    value.folderIDsByPath[moved.standardizedRelativePath] = folder.id
                    return value.event(modifiedFolderIDs: [folder.id])
                }),
                ("self-parent cycle", { value in
                    let folder = try XCTUnwrap(value.folders[value.parentID])
                    let changed = WorkspaceFolderRecord(
                        id: folder.id, rootID: folder.rootID, name: folder.name,
                        relativePath: folder.relativePath, fullPath: folder.fullPath,
                        parentFolderID: folder.id
                    )
                    value.folders[folder.id] = changed
                    return value.event(modifiedFolderIDs: [folder.id])
                })
            ]
            for (name, mutate) in rejected {
                var value = CatalogDeltaFixture(fileCount: 3)
                let previous = value.authoritative()
                let event = try mutate(&value)
                XCTAssertNil(value.patch(previous, event: event), name)
            }
            var byPath = CatalogDeltaFixture(fileCount: 3)
            let beforePathRemoval = byPath.authoritative()
            let pathRemoved = try XCTUnwrap(byPath.files[CatalogDeltaFixture.id(1000)])
            byPath.removeFile(pathRemoved)
            let pathResult = try XCTUnwrap(byPath.patch(beforePathRemoval, event: byPath.event(removedFilePaths: [pathRemoved.standardizedRelativePath])))
            XCTAssertEqual(pathResult.changedFileIDs, [pathRemoved.id])
            assertCatalogParity(pathResult.shard, byPath.authoritative(generation: 1))
            let folder = try XCTUnwrap(byPath.folders[byPath.parentID])
            let folderResult = try XCTUnwrap(byPath.patch(pathResult.shard, event: byPath.event(generation: 2, modifiedFolderIDs: [folder.id])))
            assertCatalogParity(folderResult.shard, byPath.authoritative(generation: 2))

            // Exercise the actual actor's pre-merge recovery fences at both capabilities.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "value".write(to: directory.appendingPathComponent("Old.swift"), atomically: false, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: directory) }
            let cases: [(name: String, offset: UInt64, resync: Bool, missingID: Bool, reason: WorkspaceFileContextStore.RootCatalogShardFallbackReason)] = [
                ("resync", 1, true, false, .fullResync),
                ("gap", 2, false, false, .generationGap),
                ("zero", 0, false, false, .generationGap),
                ("maximum", UInt64.max, false, false, .generationGap),
                ("invalid", 1, false, true, .patchApplicationBackstop)
            ]
            for indexed in [false, true] {
                for testCase in cases {
                    let store = WorkspaceFileContextStore(enableCatalogShardShadowValidation: false, codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
                    let root = try await store.loadRoot(path: directory.path)
                    _ = await store.searchCatalogSnapshot(requirement: indexed ? .recordsAndPathIndexes : .recordsOnly)
                    let originalValue = await store.rootCatalogShardComparisonViewForTesting(rootID: root.id)
                    let original = try XCTUnwrap(originalValue)
                    XCTAssertEqual(original.pathSearchIndex != nil, indexed, testCase.name)
                    let before = await store.storeWorkDiagnosticsSnapshot()
                    let beforeRoot = try XCTUnwrap(before.rootCatalogShards.roots.first { $0.rootID == root.id })
                    let generation = testCase.offset == 1 || testCase.offset == 2
                        ? original.appliedIndexGeneration + testCase.offset : testCase.offset
                    await store.applyAppliedIndexEventToRootCatalogShardForTesting(WorkspaceAppliedIndexBatchEvent(
                        rootID: root.id, rootPath: root.standardizedFullPath, generation: generation,
                        modifiedFileIDs: testCase.missingID ? [CatalogDeltaFixture.id(999)] : [],
                        requiresFullResync: testCase.resync
                    ))
                    let after = await store.storeWorkDiagnosticsSnapshot()
                    let afterRoot = try XCTUnwrap(after.rootCatalogShards.roots.first { $0.rootID == root.id })
                    XCTAssertEqual(afterRoot.patchCount, beforeRoot.patchCount, testCase.name)
                    XCTAssertEqual(afterRoot.authoritativeRebuildCount, beforeRoot.authoritativeRebuildCount + 1, testCase.name)
                    XCTAssertEqual(afterRoot.fallbackReasonCounts[testCase.reason, default: 0], beforeRoot.fallbackReasonCounts[testCase.reason, default: 0] + 1, testCase.name)
                    XCTAssertFalse(afterRoot.deltaStateDirty, testCase.name)
                    let rebuiltValue = await store.rootCatalogShardComparisonViewForTesting(rootID: root.id)
                    let rebuilt = try XCTUnwrap(rebuiltValue)
                    XCTAssertEqual(rebuilt.pathSearchIndex != nil, indexed, testCase.name)
                    XCTAssertEqual(rebuilt.appliedIndexGeneration, generation, testCase.name)
                    XCTAssertEqual(rebuilt.files.map(catalogFileBytes), original.files.map(catalogFileBytes), testCase.name)
                    XCTAssertEqual(rebuilt.folders.map(catalogFolderBytes), original.folders.map(catalogFolderBytes), testCase.name)
                    XCTAssertEqual(rebuilt.entries.map(catalogEntryBytes), original.entries.map(catalogEntryBytes), testCase.name)
                    if generation == UInt64.max {
                        // The next event must not overflow lastApplied + 1.
                        await store.applyAppliedIndexEventToRootCatalogShardForTesting(WorkspaceAppliedIndexBatchEvent(
                            rootID: root.id, rootPath: root.standardizedFullPath, generation: 1
                        ))
                        let overflow = await store.storeWorkDiagnosticsSnapshot()
                        let overflowRoot = try XCTUnwrap(overflow.rootCatalogShards.roots.first { $0.rootID == root.id })
                        XCTAssertEqual(overflowRoot.fallbackReasonCounts[.generationGap, default: 0], afterRoot.fallbackReasonCounts[.generationGap, default: 0] + 1)
                        XCTAssertEqual(overflowRoot.lastAppliedIndexGeneration, 1)
                        XCTAssertEqual(overflowRoot.patchCount, beforeRoot.patchCount)
                    }
                    await store.unloadRoot(id: root.id)
                }
            }
        }

        func testRepeatedMultiRecordOverlaysMatchFreshIndex() throws {
            var fixture = CatalogDeltaFixture(fileCount: 8)
            let held = fixture.authoritative()
            var current = held
            for sequence in 0 ..< 36 {
                let added = fixture.addFile(number: 100 + sequence, name: "Overlay-\(sequence).swift")
                let oldFile = try XCTUnwrap(fixture.files[CatalogDeltaFixture.id(1000)])
                let renamed = WorkspaceFileRecord(
                    id: oldFile.id, rootID: oldFile.rootID, name: sequence.isMultiple(of: 2) ? "Match.swift" : "Gone.md",
                    relativePath: "Sources/" + (sequence.isMultiple(of: 2) ? "Match.swift" : "Gone.md"),
                    fullPath: fixture.root.fullPath + "/Sources/" + (sequence.isMultiple(of: 2) ? "Match.swift" : "Gone.md"),
                    parentFolderID: oldFile.parentFolderID, modificationDate: oldFile.modificationDate
                )
                fixture.removeFile(oldFile)
                fixture.files[renamed.id] = renamed
                fixture.fileIDsByPath[renamed.standardizedRelativePath] = renamed.id
                let event = fixture.event(generation: UInt64(sequence + 1), upsertedFiles: [added], modifiedFileIDs: [renamed.id])
                let result = try XCTUnwrap(fixture.patch(current, event: event))
                XCTAssertEqual(result.shard.pathSearchIndex?.buildKind, .overlay)
                current = result.shard
                if [0, 16, 33, 35].contains(sequence) {
                    assertCatalogParity(current, fixture.authoritative(generation: UInt64(sequence + 1)))
                }
            }
            let metrics = try XCTUnwrap(current.pathSearchIndex?.overlayHistoryMetricsForTesting)
            XCTAssertEqual(metrics.compactedPageCount, 0)
            XCTAssertEqual(metrics.compactedPayloadCount, 0)
            XCTAssertLessThanOrEqual(metrics.totalPayloadCount, 1)
            XCTAssertEqual(held.files.count, 8)
            XCTAssertEqual(held.pathSearchIndex?.search("Overlay", limit: 100).count, 0)
        }

        func testDeltaMergeWorkIsLinearAcrossCatalogSizes() throws {
            for count in [64, 1024, 16384] {
                var fixture = CatalogDeltaFixture(fileCount: count)
                let previous = fixture.authoritative()
                // Reverse the input order so this also exercises replacement sorting.
                let additions = [
                    fixture.addFile(number: count + 10000, name: "Z-last.swift"),
                    fixture.addFile(number: count + 10001, name: "A-first.swift")
                ]
                let event = fixture.event(generation: 1, upsertedFiles: additions)
                let patched = try assertBoundedCatalogPatch(fixture, previous: previous, event: event)
                assertCatalogParity(patched, fixture.authoritative(generation: 1))
            }
        }

        func testMaterializedDeltaParityAt200001Files() throws {
            var fixture = CatalogDeltaFixture(fileCount: 200_001)
            fixture.managedOnlyFileIDs = [CatalogDeltaFixture.id(201_000)]
            let held = fixture.authoritative()
            XCTAssertEqual(fixture.files.count, 200_001)
            XCTAssertEqual(held.files.count, 200_000)
            var current = held
            let heldFirst = try catalogFileBytes(XCTUnwrap(held.files.first))
            // Exercise the same four checkpoints as the original #1573 benchmark, but
            // guard work and base ownership rather than machine-dependent elapsed time.
            for checkpoint in 0 ..< 4 {
                var changed: [WorkspaceFileRecord] = []
                var upsertedFolders: [WorkspaceFolderRecord] = []
                var removed: [UUID] = []
                var modified: [UUID] = []
                if checkpoint == 0 {
                    let newParent = fixture.addFolder(number: 30, name: "Nested")
                    let shared = try XCTUnwrap(fixture.folders[fixture.parentID])
                    upsertedFolders = [newParent, shared, shared]
                    changed = [
                        fixture.addFile(number: 300_000, name: "New.swift", parentID: newParent.id),
                        fixture.addFile(number: 300_001, name: "New.md")
                    ]
                } else if checkpoint == 1 {
                    for number in [1000, 1100] {
                        let file = try XCTUnwrap(fixture.files[CatalogDeltaFixture.id(number)])
                        let replacement = WorkspaceFileRecord(
                            id: file.id, rootID: file.rootID, name: file.name,
                            relativePath: file.relativePath, fullPath: file.fullPath,
                            parentFolderID: file.parentFolderID,
                            modificationDate: Date(timeIntervalSinceReferenceDate: 2)
                        )
                        fixture.files[file.id] = replacement
                        modified.append(file.id)
                    }
                } else if checkpoint == 2 {
                    let file = try XCTUnwrap(fixture.files[CatalogDeltaFixture.id(1200)])
                    fixture.removeFile(file)
                    removed = [file.id]
                    changed = [fixture.addFile(number: 300_002, name: file.name)]
                } else {
                    // Actual overlay history crosses two page transitions, retaining the same base.
                    for sequence in 0 ..< 34 {
                        let additions = [
                            fixture.addFile(number: 400_000 + sequence * 2, name: "Overlay-\(sequence).swift"),
                            fixture.addFile(number: 400_001 + sequence * 2, name: "Overlay-\(sequence).md")
                        ]
                        let event = fixture.event(generation: UInt64(4 + sequence), upsertedFiles: additions)
                        current = try assertBoundedCatalogPatch(fixture, previous: current, event: event)
                    }
                    changed = [
                        fixture.addFile(number: 400_068, name: "Overlay-34.swift"),
                        fixture.addFile(number: 400_069, name: "Overlay-34.md")
                    ]
                }
                let generation = UInt64(checkpoint == 3 ? 38 : checkpoint + 1)
                let event = fixture.event(
                    generation: generation,
                    upsertedFiles: changed,
                    upsertedFolders: upsertedFolders,
                    removedFileIDs: removed,
                    modifiedFileIDs: modified
                )
                current = try assertBoundedCatalogPatch(fixture, previous: current, event: event)
                let reference = fixture.authoritative(generation: generation)
                assertCatalogParity(current, reference)
                XCTAssertEqual(try catalogFileBytes(XCTUnwrap(held.files.first)), heldFirst)
            }
        }
    }

    private struct CatalogDeltaFixture {
        static func id(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", value))!
        }

        let root = WorkspaceRootRecord(id: id(1), name: "Root", fullPath: "/catalog-delta")
        let lifetimeID = id(2)
        let parentID = id(10)
        var files: [UUID: WorkspaceFileRecord] = [:]
        var folders: [UUID: WorkspaceFolderRecord] = [:]
        var managedOnlyFileIDs = Set<UUID>()
        var fileIDsByPath: [String: UUID] = [:]
        var folderIDsByPath: [String: UUID] = [:]

        init(fileCount: Int) {
            let sentinel = WorkspaceFolderRecord(
                id: root.id,
                rootID: root.id,
                name: root.name,
                relativePath: "",
                fullPath: root.fullPath,
                parentFolderID: nil
            )
            let parent = WorkspaceFolderRecord(
                id: parentID,
                rootID: root.id,
                name: "Sources",
                relativePath: "Sources",
                fullPath: root.fullPath + "/Sources",
                parentFolderID: root.id
            )
            folders = [sentinel.id: sentinel, parent.id: parent]
            folderIDsByPath = ["": sentinel.id, "Sources": parent.id]
            for index in 0 ..< fileCount {
                let suffix = index.isMultiple(of: 3) ? "swift" : "md"
                let accent = index.isMultiple(of: 5) ? "caf\u{00E9}-" : ""
                _ = addFile(number: index, name: String(format: "File-%@%06d.%@", accent, index, suffix))
            }
        }

        mutating func addFolder(number: Int, name: String) -> WorkspaceFolderRecord {
            let folder = WorkspaceFolderRecord(
                id: Self.id(number),
                rootID: root.id,
                name: name,
                relativePath: "Sources/" + name,
                fullPath: root.fullPath + "/Sources/" + name,
                parentFolderID: parentID
            )
            folders[folder.id] = folder
            folderIDsByPath[folder.standardizedRelativePath] = folder.id
            return folder
        }

        mutating func addFile(number: Int, name: String, parentID: UUID? = nil) -> WorkspaceFileRecord {
            let parent = folders[parentID ?? self.parentID]!
            let file = WorkspaceFileRecord(
                id: Self.id(1000 + number),
                rootID: root.id,
                name: name,
                relativePath: parent.standardizedRelativePath + "/" + name,
                fullPath: parent.fullPath + "/" + name,
                parentFolderID: parent.id,
                modificationDate: Date(timeIntervalSinceReferenceDate: 1)
            )
            files[file.id] = file
            fileIDsByPath[file.standardizedRelativePath] = file.id
            return file
        }

        mutating func removeFile(_ file: WorkspaceFileRecord) {
            files.removeValue(forKey: file.id)
            fileIDsByPath.removeValue(forKey: file.standardizedRelativePath)
        }

        func event(
            generation: UInt64 = 1,
            upsertedFiles: [WorkspaceFileRecord] = [],
            upsertedFolders: [WorkspaceFolderRecord] = [],
            removedFileIDs: [UUID] = [],
            removedFolderIDs: [UUID] = [],
            removedFilePaths: [String] = [],
            removedFolderPaths: [String] = [],
            modifiedFileIDs: [UUID] = [],
            modifiedFolderIDs: [UUID] = []
        ) -> WorkspaceAppliedIndexBatchEvent {
            WorkspaceAppliedIndexBatchEvent(
                rootID: root.id,
                rootPath: root.standardizedFullPath,
                generation: generation,
                upsertedFiles: upsertedFiles,
                upsertedFolders: upsertedFolders,
                removedFileIDs: removedFileIDs,
                removedFolderIDs: removedFolderIDs,
                removedFilePaths: removedFilePaths,
                removedFolderPaths: removedFolderPaths,
                modifiedFileIDs: modifiedFileIDs,
                modifiedFolderIDs: modifiedFolderIDs
            )
        }

        func authoritative(generation: UInt64 = 0, requiresPathIndexes: Bool = true) -> WorkspaceFileContextStore.RootCatalogShardComparisonView {
            WorkspaceFileContextStore.authoritativeRootCatalogShardForTesting(
                root: root, lifetimeID: lifetimeID, topologyGeneration: 1, appliedIndexGeneration: generation,
                filesByID: files, foldersByID: folders, managedOnlyFileIDs: managedOnlyFileIDs,
                requiresPathIndexes: requiresPathIndexes
            )
        }

        func patch(_ old: WorkspaceFileContextStore.RootCatalogShardComparisonView, event: WorkspaceAppliedIndexBatchEvent)
            -> (shard: WorkspaceFileContextStore.RootCatalogShardComparisonView, logicalMutationCount: Int, changedFileIDs: Set<UUID>, work: WorkspaceFileContextStore.RootCatalogPatchWork)?
        {
            WorkspaceFileContextStore.patchedRootCatalogShardForTesting(
                previous: old, root: root, event: event, filesByID: files, foldersByID: folders,
                fileIDsByPath: fileIDsByPath, folderIDsByPath: folderIDsByPath,
                managedOnlyFileIDs: managedOnlyFileIDs
            )
        }
    }

    /// O(N + D log D) merge: one file pass, two folder passes, and sorting only D
    /// replacements. The D² comparison allowance is a conservative sorting bound for
    /// these tiny deltas, not a runner calibration. Materializing flat arrays is O(N).
    private func assertBoundedCatalogPatch(
        _ fixture: CatalogDeltaFixture,
        previous: WorkspaceFileContextStore.RootCatalogShardComparisonView,
        event: WorkspaceAppliedIndexBatchEvent,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> WorkspaceFileContextStore.RootCatalogShardComparisonView {
        let observer = WorkspaceFileSearchCatalogBuildObserver()
        let result = try WorkspaceFileSearchDebugContext.$catalogBuildObserver.withValue(observer) {
            try XCTUnwrap(fixture.patch(previous, event: event), file: file, line: line)
        }
        let work = result.work
        let fileDelta = Set(event.upsertedFiles.map(\.id) + event.modifiedFileIDs).count
        let folderDelta = Set(event.upsertedFolders.map(\.id) + event.modifiedFolderIDs).count
        XCTAssertEqual(work.fileVisits, previous.files.count, file: file, line: line)
        XCTAssertEqual(work.folderVisits, previous.folders.count * 2, file: file, line: line)
        XCTAssertLessThanOrEqual(work.sortedFileCount, fileDelta, file: file, line: line)
        XCTAssertLessThanOrEqual(work.sortedFolderCount, folderDelta, file: file, line: line)
        XCTAssertLessThanOrEqual(work.fileComparisons, previous.files.count + fileDelta + fileDelta * fileDelta, file: file, line: line)
        XCTAssertLessThanOrEqual(work.folderComparisons, previous.folders.count + folderDelta + folderDelta * folderDelta, file: file, line: line)
        XCTAssertEqual(observer.snapshot().sortInvocationCount, 0, "No authoritative catalog sort during a patch", file: file, line: line)
        let oldIndex = try XCTUnwrap(previous.pathSearchIndex, file: file, line: line)
        let newIndex = try XCTUnwrap(result.shard.pathSearchIndex, file: file, line: line)
        XCTAssertTrue(newIndex.baseOwnerForTesting === oldIndex.baseOwnerForTesting, "A small delta must not rebuild the full path index", file: file, line: line)
        XCTAssertNotEqual(newIndex.buildKind, .full, file: file, line: line)
        return result.shard
    }

    private func catalogFileBytes(_ file: WorkspaceFileRecord) -> [[UInt8]] {
        [
            file.id.uuidString,
            file.rootID.uuidString,
            file.name,
            file.relativePath,
            file.standardizedRelativePath,
            file.fullPath,
            file.standardizedFullPath,
            file.parentFolderID?.uuidString ?? "nil",
            file.modificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "nil"
        ].map { Array($0.utf8) }
    }

    private func catalogFolderBytes(_ folder: WorkspaceFolderRecord) -> [[UInt8]] {
        [
            folder.id.uuidString,
            folder.rootID.uuidString,
            folder.name,
            folder.relativePath,
            folder.standardizedRelativePath,
            folder.fullPath,
            folder.standardizedFullPath,
            folder.parentFolderID?.uuidString ?? "nil",
            folder.modificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "nil"
        ].map { Array($0.utf8) }
    }

    private func catalogEntryBytes(_ entry: WorkspaceSearchCatalogEntry) -> [[UInt8]] {
        [
            entry.id.uuidString,
            entry.rootID.uuidString,
            entry.rootName,
            entry.rootPath,
            entry.name,
            entry.relativePath,
            entry.standardizedRelativePath,
            entry.fullPath,
            entry.standardizedFullPath,
            entry.displayPath
        ].map { Array($0.utf8) }
    }

    private func assertCatalogParity(
        _ actual: WorkspaceFileContextStore.RootCatalogShardComparisonView,
        _ expected: WorkspaceFileContextStore.RootCatalogShardComparisonView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.files.count, expected.files.count, file: file, line: line)
        for (lhs, rhs) in zip(actual.files, expected.files) {
            XCTAssertEqual(catalogFileBytes(lhs), catalogFileBytes(rhs), file: file, line: line)
        }
        XCTAssertEqual(actual.folders.count, expected.folders.count, file: file, line: line)
        for (lhs, rhs) in zip(actual.folders, expected.folders) {
            XCTAssertEqual(catalogFolderBytes(lhs), catalogFolderBytes(rhs), file: file, line: line)
        }
        XCTAssertEqual(actual.entries.count, expected.entries.count, file: file, line: line)
        for (lhs, rhs) in zip(actual.entries, expected.entries) {
            XCTAssertEqual(catalogEntryBytes(lhs), catalogEntryBytes(rhs), file: file, line: line)
        }
        XCTAssertEqual(actual.projectionFiles.count, expected.projectionFiles.count, file: file, line: line)
        for (lhs, rhs) in zip(actual.projectionFiles, expected.projectionFiles) {
            XCTAssertEqual(catalogFileBytes(lhs), catalogFileBytes(rhs), file: file, line: line)
        }
        XCTAssertEqual(actual.projectionLanguages.map { Array($0.utf8) }, expected.projectionLanguages.map { Array($0.utf8) }, file: file, line: line)
        XCTAssertEqual(actual.projectionFileIndexByID, expected.projectionFileIndexByID, file: file, line: line)
        XCTAssertEqual(actual.appliedIndexGeneration, expected.appliedIndexGeneration, file: file, line: line)
        for query in ["File", "Sources File", "caf\u{00E9}", "cafe\u{0301}", "*.swift", "New", "Overlay", "Match", "Gone", "/catalog-delta/Sources", "missing", ""] {
            for limit in [0, 1, 7, actual.files.count + 1] {
                let lhs = actual.pathSearchIndex?.search(query, limit: limit) ?? []
                let rhs = expected.pathSearchIndex?.search(query, limit: limit) ?? []
                XCTAssertEqual(lhs.count, rhs.count, file: file, line: line)
                for (a, b) in zip(lhs, rhs) {
                    XCTAssertEqual(catalogEntryBytes(a.entry), catalogEntryBytes(b.entry), file: file, line: line)
                    XCTAssertEqual(a.score, b.score, file: file, line: line)
                    XCTAssertEqual(Array(a.tieBreakKey.utf8), Array(b.tieBreakKey.utf8), file: file, line: line)
                }
            }
        }
    }
#endif
final class WorkspaceRootCatalogNoOpTests: XCTestCase {
    func testNestedAddUnderUnchangedAncestorsPatchesAtCapOne() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let before = await counts(fixture)
        let oldValue = await fixture.store.appliedIndexRootSnapshot(rootID: fixture.root.id)
        let old = try XCTUnwrap(oldValue)
        let events = await fixture.store.appliedIndexEvents()
        var iterator = events.makeAsyncIterator()
        try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(rootID: fixture.root.id, deltas: [.fileAdded("parent/new.swift")])
        let eventValue = await iterator.next()
        let event = try XCTUnwrap(eventValue)
        XCTAssertEqual(event.upsertedFiles.map(\.relativePath), ["parent/new.swift"])
        XCTAssertEqual(event.upsertedFolders.map(\.relativePath), ["parent"])
        let after = await counts(fixture)
        XCTAssertEqual(after.patches, before.patches + 1)
        XCTAssertEqual(after.rebuilds, before.rebuilds)
        let currentValue = await fixture.store.appliedIndexRootSnapshot(rootID: fixture.root.id)
        let current = try XCTUnwrap(currentValue)
        XCTAssertEqual(current.folders, old.folders)
        XCTAssertEqual(current.generation, old.generation + 1)
        try await assertAuthoritativeParity(fixture)
        await fixture.store.unloadRoot(id: fixture.root.id)
    }

    func testNewAncestorStillCountsTowardCapOne() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let before = await counts(fixture)
        try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(rootID: fixture.root.id, deltas: [.folderAdded("parent/new"), .folderAdded("parent/new/deep")])
        let after = await counts(fixture)
        XCTAssertEqual(after.thresholds, before.thresholds + 1)
        XCTAssertEqual(after.rebuilds, before.rebuilds + 1)
        XCTAssertEqual(after.patches, before.patches)
        try await assertAuthoritativeParity(fixture)
        await fixture.store.unloadRoot(id: fixture.root.id)
    }

    func testMixedBatchesPreserveUnchangedUpsertsAndAuthoritativeParity() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let before = await counts(fixture)
        try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(rootID: fixture.root.id, deltas: [.fileAdded("old.swift"), .fileAdded("new.swift")])
        let first = await counts(fixture)
        XCTAssertEqual(first.patches, before.patches + 1)
        XCTAssertEqual(first.rebuilds, before.rebuilds)
        let oldFile = await fixture.store.file(rootID: fixture.root.id, relativePath: "old.swift")
        XCTAssertNotNil(oldFile)
        try await assertAuthoritativeParity(fixture)
        let batches: [[FileSystemDelta]] = [
            [.fileAdded("parent/new.swift")],
            [.fileModified("old.swift", Date(timeIntervalSince1970: 100)), .folderModified("parent", Date(timeIntervalSince1970: 100))],
            [.fileRemoved("parent/old.swift"), .fileAdded("parent/renamed.swift")],
            [.folderRemoved("parent"), .fileAdded("reborn/new.swift")],
            [.fileAdded("reborn/new.swift")]
        ]
        for batch in batches {
            let prior = await counts(fixture)
            try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(rootID: fixture.root.id, deltas: batch)
            if case .fileModified? = batch.first {
                let current = await counts(fixture)
                XCTAssertEqual(current.patches, prior.patches + 1)
                XCTAssertEqual(current.rebuilds, prior.rebuilds)
            }
            try await assertAuthoritativeParity(fixture)
        }
        await fixture.store.unloadRoot(id: fixture.root.id)
    }

    func testEffectiveFolderAddKeepsUnchangedFolderUpsert() async throws {
        let fixture = try await makeFixture(shadowValidation: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let before = await counts(fixture)
        try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(
            rootID: fixture.root.id,
            deltas: [.folderAdded("parent"), .folderAdded("fresh")]
        )
        let after = await counts(fixture)
        XCTAssertEqual(after.patches, before.patches + 1)
        XCTAssertEqual(after.rebuilds, before.rebuilds)
        try await assertAuthoritativeParity(fixture)
        await fixture.store.unloadRoot(id: fixture.root.id)
    }

    func testMixedNoOpAndImplicitFolderAncestorsUseAuthoritativeFallback() async throws {
        let fixture = try await makeFixture(shadowValidation: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let before = await counts(fixture)
        try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(
            rootID: fixture.root.id,
            deltas: [.folderAdded("parent"), .folderAdded("fresh/deep")]
        )
        let after = await counts(fixture)
        XCTAssertEqual(after.rebuilds, before.rebuilds + 1)
        XCTAssertEqual(after.patches, before.patches)
        try await assertAuthoritativeParity(fixture)
        await fixture.store.unloadRoot(id: fixture.root.id)
    }

    func testReloadRestoresSameCatalogAfterNestedPatch() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try Data().write(to: fixture.directory.appendingPathComponent("parent/new.swift"))
        try await fixture.store.applyIndexDeltasWithFakeDiskForTesting(rootID: fixture.root.id, deltas: [.fileAdded("parent/new.swift")])
        let beforeValue = await fixture.store.rootContextSnapshot()
        let before = try XCTUnwrap(beforeValue?.catalog.rootPathIndexes.first)
        let expected = before.entries.map { Array($0.standardizedRelativePath.utf8) }
        await fixture.store.unloadRoot(id: fixture.root.id)
        let restarted = WorkspaceFileContextStore(codeMapsGloballyDisabled: true, codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let root = try await restarted.loadRoot(path: fixture.directory.path)
        let reloadedValue = await restarted.rootContextSnapshot()
        let reloaded = try XCTUnwrap(reloadedValue?.catalog.rootPathIndexes.first)
        XCTAssertEqual(reloaded.entries.map { Array($0.standardizedRelativePath.utf8) }, expected)
        XCTAssertTrue(Set(reloaded.entries.map(\.id)).isDisjoint(with: before.entries.map(\.id)))
        for query in ["File", "new", "swift"] {
            XCTAssertEqual(reloaded.search(query, limit: 1024).map { Array($0.entry.standardizedRelativePath.utf8) }, before.search(query, limit: 1024).map { Array($0.entry.standardizedRelativePath.utf8) })
        }
        await restarted.unloadRoot(id: root.id)
    }

    func testRecordEqualityPreservesUnicodeBytesParentsAndDates() {
        let rootID = UUID(), id = UUID(), parent = UUID()
        func file(_ path: String, parentID: UUID? = parent, date: Date? = nil) -> WorkspaceFileRecord {
            WorkspaceFileRecord(id: id, rootID: rootID, name: path, relativePath: path, fullPath: "/tmp/" + path, parentFolderID: parentID, modificationDate: date)
        }
        func folder(_ path: String, parentID: UUID? = parent, date: Date? = nil) -> WorkspaceFolderRecord {
            WorkspaceFolderRecord(id: id, rootID: rootID, name: path, relativePath: path, fullPath: "/tmp/" + path, parentFolderID: parentID, modificationDate: date)
        }
        XCTAssertEqual(file("é"), file("e\u{301}"))
        XCTAssertFalse(file("é").isByteIdentical(to: file("e\u{301}")))
        XCTAssertFalse(folder("é").isByteIdentical(to: folder("e\u{301}")))
        XCTAssertTrue(file("File.swift").isByteIdentical(to: file("File.swift")))
        XCTAssertTrue(folder("Folder").isByteIdentical(to: folder("Folder")))
        XCTAssertFalse(file("File.swift").isByteIdentical(to: file("File.swift", parentID: nil)))
        XCTAssertFalse(folder("Folder").isByteIdentical(to: folder("Folder", parentID: nil)))
        XCTAssertFalse(file("File.swift").isByteIdentical(to: file("File.swift", date: .distantPast)))
        XCTAssertFalse(folder("Folder").isByteIdentical(to: folder("Folder", date: .distantPast)))
    }

    private struct Fixture {
        let directory: URL
        let store: WorkspaceFileContextStore
        let root: WorkspaceRootRecord
    }

    private func makeFixture(shadowValidation: Bool = true) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("parent"), withIntermediateDirectories: true)
        for path in ["old.swift", "parent/old.swift"] {
            try Data().write(to: directory.appendingPathComponent(path))
        }
        let store = WorkspaceFileContextStore(enableCatalogShardShadowValidation: shadowValidation, codeMapsGloballyDisabled: true, codemapGraphIndexBuildLaunchPolicyForTesting: .disabled)
        let root = try await store.loadRoot(path: directory.path)
        _ = await store.rootContextSnapshot()
        return Fixture(directory: directory, store: store, root: root)
    }

    private func counts(_ fixture: Fixture) async -> (patches: Int, rebuilds: Int, thresholds: Int) {
        let diagnostics = await fixture.store.storeWorkDiagnosticsSnapshot()
        let root = diagnostics.rootCatalogShards.roots.first { $0.rootID == fixture.root.id }!
        return (root.patchCount, root.authoritativeRebuildCount, root.fallbackReasonCounts[.patchThresholdExceeded] ?? 0)
    }

    private func assertAuthoritativeParity(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) async throws {
        let priorValue = await fixture.store.rootContextSnapshot()
        let prior = try XCTUnwrap(priorValue?.catalog.rootPathIndexes.first)
        let projectionValue = await fixture.store.catalogProjectionForTesting(rootID: fixture.root.id)
        let projection = try XCTUnwrap(projectionValue)
        let canonicalValue = await fixture.store.appliedIndexRootSnapshot(rootID: fixture.root.id)
        let canonical = try XCTUnwrap(canonicalValue)
        let lifetime = try await fixture.store.rootLifetimeIDForTesting(rootID: fixture.root.id)
        await fixture.store.applyAppliedIndexEventToRootCatalogShardForTesting(.init(rootID: fixture.root.id, rootPath: fixture.root.fullPath, generation: canonical.generation, rootLifetimeID: lifetime, requiresFullResync: true))
        let rebuiltValue = await fixture.store.rootContextSnapshot()
        let rebuilt = try XCTUnwrap(rebuiltValue?.catalog.rootPathIndexes.first)
        let authoritativeValue = await fixture.store.catalogProjectionForTesting(rootID: fixture.root.id)
        let authoritative = try XCTUnwrap(authoritativeValue)
        XCTAssertTrue(projection.files.elementsEqual(authoritative.files, by: { $0.isByteIdentical(to: $1) }), file: file, line: line)
        XCTAssertTrue(projection.folders.elementsEqual(authoritative.folders, by: { $0.isByteIdentical(to: $1) }), file: file, line: line)
        XCTAssertEqual(projection.languages, authoritative.languages, file: file, line: line)
        XCTAssertEqual(projection.indexByID, authoritative.indexByID, file: file, line: line)
        XCTAssertEqual(prior.entries.count, rebuilt.entries.count, file: file, line: line)
        for (actual, expected) in zip(prior.entries, rebuilt.entries) {
            XCTAssertTrue(actual.isByteIdentical(to: expected), file: file, line: line)
        }
        for query in ["", "new", "swift", "old"] {
            XCTAssertEqual(prior.search(query, limit: 1024).map(\.entry.id), rebuilt.search(query, limit: 1024).map(\.entry.id), file: file, line: line)
        }
    }
}
