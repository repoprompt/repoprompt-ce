import Foundation
import RepoPromptDomainRuntime
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceContextTestSupport
import XCTest

final class WorkspaceRuntimeRegistryTests: XCTestCase {
    func testConcurrentReattachmentsPreserveContextAndNeverPublishPhantomChanges() async {
        let domain = DomainWorkspaceRuntimeRegistry()
        let registry = WorkspaceRuntimeRegistry(domainRegistry: domain, makeFileContextStore: { WorkspaceFileContextStore() })
        let workspaceID = UUID()
        let contextID = UUID()
        let roots = ["/tmp/project"]

        // Regardless of scheduling order, every request carries exactly the same binding.
        let initial = await registry.acquire(workspaceID: workspaceID, viewportID: .window(1), contextID: contextID, rootPaths: roots)
        for _ in 0 ..< 10 {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0 ..< 16 {
                    group.addTask {
                        _ = await registry.acquire(workspaceID: workspaceID, viewportID: .window(1), contextID: contextID, rootPaths: roots)
                    }
                }
            }
            let current = await domain.attachment(for: .window(1))
            XCTAssertEqual(current, initial.receipt.attachment)
        }
        let snapshot = await domain.snapshot()
        XCTAssertEqual(snapshot.publicationSequence, initial.receipt.sequence, "Identical attachments must not publish a transient nil context")
        let changed = await registry.updateContext(viewportID: .window(1), contextID: nil)
        XCTAssertTrue(changed, "An explicit request to clear the context must still work")
        let cleared = await domain.attachment(for: .window(1))
        XCTAssertNil(cleared?.activeContextID)
        XCTAssertEqual(cleared?.rootPaths, roots)
        await registry.shutdown()
    }

    func testMultipleViewportsShareSingleRuntimeAndDeduplicateRootLoads() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceRuntimeRegistryTests-\(UUID().uuidString)", isDirectory: true)
        let repoA = tempRoot.appendingPathComponent("repo-a", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try "struct Alpha {}".write(to: repoA.appendingPathComponent("Alpha.swift"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let domainRegistry = DomainWorkspaceRuntimeRegistry()
        let registry = WorkspaceRuntimeRegistry(
            domainRegistry: domainRegistry,
            makeFileContextStore: { WorkspaceFileContextStore() }
        )
        let workspaceID = UUID()
        let headlessID = UUID()

        let lease1 = await registry.acquire(
            workspaceID: workspaceID,
            viewportID: .window(1),
            rootPaths: [repoA.path]
        )
        let lease2 = await registry.acquire(
            workspaceID: workspaceID,
            viewportID: .window(2),
            rootPaths: [repoA.path]
        )
        let lease3 = await registry.acquire(
            workspaceID: workspaceID,
            viewportID: .headless(headlessID),
            rootPaths: [repoA.path]
        )

        // All three viewports receive the exact same WorkspaceRuntime, store, and search service.
        XCTAssertTrue(lease1.runtime === lease2.runtime)
        XCTAssertTrue(lease1.runtime === lease3.runtime)
        XCTAssertTrue(lease1.runtime.fileContextStore === lease2.runtime.fileContextStore)
        XCTAssertTrue(lease1.runtime.searchService === lease3.runtime.searchService)
        let viewportCount = await registry.attachedViewportCount(for: workspaceID)
        XCTAssertEqual(viewportCount, 3)

        // Repeated root loads across viewports deduplicate to a single primary root load.
        let ids1 = try await lease1.runtime.ensureRootsLoaded([repoA.path])
        let ids2 = try await lease2.runtime.ensureRootsLoaded([repoA.path])
        XCTAssertEqual(ids1.count, 1)
        XCTAssertEqual(ids1, ids2)
        let loadCount = await lease1.runtime.primaryRootLoadCount()
        XCTAssertEqual(loadCount, 1)

        let handoff = try await lease1.runtime.fileContextStore.loadRootForPresentation(
            path: repoA.path, respectRepoIgnore: true, respectCursorignore: false,
            skipSymlinks: false, enableHierarchicalIgnores: true
        )
        await lease1.runtime.fileContextStore.settleRootPresentation(
            handoff, attached: true, detachIfUnowned: false, viewportID: .window(1)
        )

        // Releasing Window 1 and Window 2 keeps the runtime & loaded roots alive for the headless viewport.
        _ = await registry.release(viewportID: .window(1))
        _ = await registry.release(viewportID: .window(2))
        let countAfterPeerDetach = await registry.attachedViewportCount(for: workspaceID)
        XCTAssertEqual(countAfterPeerDetach, 1)
        let retainedAfterPeerDetach = await lease3.runtime.retainedRootPaths()
        XCTAssertEqual(retainedAfterPeerDetach.count, 1)
        let liveRoots = await lease3.runtime.fileContextStore.rootRefs(scope: .visibleWorkspace)
        XCTAssertEqual(liveRoots.count, 1)

        // Releasing the final viewport tears down the runtime and unloads roots.
        _ = await registry.release(viewportID: .headless(headlessID))
        let tornDownRuntime = await registry.runtime(for: workspaceID)
        XCTAssertNil(tornDownRuntime)
        let isStillActive = await domainRegistry.isWorkspaceActive(workspaceID)
        XCTAssertFalse(isStillActive)
        let remainingRoots = await lease3.runtime.fileContextStore.rootRefs()
        XCTAssertTrue(remainingRoots.isEmpty)
    }

    func testReconcileRootsSupportsMonorepoFolderAddAndRemoveAndSwitchTeardown() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceRuntimeMonorepoTests-\(UUID().uuidString)", isDirectory: true)
        let pkgA = tempRoot.appendingPathComponent("packages/alpha", isDirectory: true)
        let pkgB = tempRoot.appendingPathComponent("packages/beta", isDirectory: true)
        let otherRepo = tempRoot.appendingPathComponent("other", isDirectory: true)
        for dir in [pkgA, pkgB, otherRepo] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "let x = 1".write(to: dir.appendingPathComponent("File.swift"), atomically: true, encoding: .utf8)
        }
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let registry = WorkspaceRuntimeRegistry(
            makeFileContextStore: { WorkspaceFileContextStore() }
        )
        let monorepoID = UUID()
        let otherID = UUID()

        let leaseA = await registry.acquire(
            workspaceID: monorepoID,
            viewportID: .window(42),
            rootPaths: [pkgA.path]
        )
        _ = try await leaseA.runtime.reconcileRoots([pkgA.path, pkgB.path])
        let bothPaths = await leaseA.runtime.retainedRootPaths()
        XCTAssertEqual(bothPaths.count, 2)
        let bothRootRefs = await leaseA.runtime.fileContextStore.rootRefs()
        XCTAssertEqual(bothRootRefs.count, 2)

        // Removing one subfolder unloads only that root while keeping pkgA intact.
        _ = try await leaseA.runtime.reconcileRoots([pkgA.path])
        let remainingPaths = await leaseA.runtime.retainedRootPaths()
        XCTAssertEqual(remainingPaths.count, 1)
        let remainingRootRefs = await leaseA.runtime.fileContextStore.rootRefs()
        XCTAssertEqual(remainingRootRefs.count, 1)

        // Switching the sole window to another workspace tears down the monorepo runtime automatically.
        let leaseB = await registry.acquire(
            workspaceID: otherID,
            viewportID: .window(42),
            rootPaths: [otherRepo.path]
        )
        XCTAssertFalse(leaseA.runtime === leaseB.runtime)
        let monorepoRuntimeAfterSwitch = await registry.runtime(for: monorepoID)
        XCTAssertNil(monorepoRuntimeAfterSwitch)
        let monorepoRefsAfterSwitch = await leaseA.runtime.fileContextStore.rootRefs()
        XCTAssertTrue(monorepoRefsAfterSwitch.isEmpty)
        let activeIDs = await registry.activeWorkspaceIDs()
        XCTAssertEqual(activeIDs, [otherID])

        await registry.shutdown()
        let activeIDsAfterShutdown = await registry.activeWorkspaceIDs()
        XCTAssertTrue(activeIDsAfterShutdown.isEmpty)
    }

    func testViewportReleaseDetachesPresentationsAndTearDownClearsLingeringViewportsWhileHonoringRetentions() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceRuntimeViewportTeardownTests-\(UUID().uuidString)", isDirectory: true)
        let repoA = tempRoot.appendingPathComponent("repoA", isDirectory: true)
        let repoB = tempRoot.appendingPathComponent("repoB", isDirectory: true)
        for dir in [repoA, repoB] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "let v = 1".write(to: dir.appendingPathComponent("Main.swift"), atomically: true, encoding: .utf8)
        }
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let registry = WorkspaceRuntimeRegistry(
            makeFileContextStore: { WorkspaceFileContextStore() }
        )
        let workspaceID = UUID()
        let windowViewport = DomainWorkspaceViewportID.window(77)
        let headlessViewport = DomainWorkspaceViewportID.headless(UUID())

        let lease1 = await registry.acquire(workspaceID: workspaceID, viewportID: windowViewport, rootPaths: [repoA.path])
        let lease2 = await registry.acquire(workspaceID: workspaceID, viewportID: headlessViewport, rootPaths: [repoA.path])
        let store = lease1.runtime.fileContextStore
        XCTAssertTrue(store === lease2.runtime.fileContextStore)

        // Attach root presentation for both GUI window and headless viewport.
        let handoff1 = try await store.loadRootForPresentation(
            path: repoA.path,
            respectRepoIgnore: true,
            respectCursorignore: false,
            skipSymlinks: false,
            enableHierarchicalIgnores: true
        )
        await store.settleRootPresentation(handoff1, attached: true, detachIfUnowned: false, viewportID: windowViewport)
        let handoff2 = try await store.loadRootForPresentation(
            path: repoA.path,
            respectRepoIgnore: true,
            respectCursorignore: false,
            skipSymlinks: false,
            enableHierarchicalIgnores: true
        )
        await store.settleRootPresentation(handoff2, attached: true, detachIfUnowned: false, viewportID: headlessViewport)

        // Releasing the GUI window automatically detaches its presentation while keeping the root live for headlessViewport.
        _ = await registry.release(viewportID: windowViewport)
        let rootsAfterFirstRelease = await store.rootRefs()
        XCTAssertEqual(rootsAfterFirstRelease.count, 1)

        // Acquire an explicit retention lease on repoB via reconcileRoots, then remove repoB while retained.
        _ = try await lease2.runtime.reconcileRoots([repoA.path, repoB.path])
        let explicitRetention = try await store.loadOrJoinAndRetainPrimaryRoot(
            path: repoB.path,
            fileSystemSettings: WorkspaceRuntime.defaultFileSystemSettings
        )
        _ = try await lease2.runtime.reconcileRoots([repoA.path])
        let rootsWhileRepoBRetained = await store.rootRefs()
        XCTAssertTrue(
            rootsWhileRepoBRetained.contains(where: { $0.id == explicitRetention.root.id }),
            "reconcileRoots must preserve explicitly retained roots"
        )

        let visibleAfterRemoval = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertFalse(visibleAfterRemoval.contains { $0.id == explicitRetention.root.id })
        _ = try await lease2.runtime.reconcileRoots([repoA.path, repoB.path])
        let visibleAfterRejoin = await store.rootRefs(scope: .visibleWorkspace)
        XCTAssertTrue(visibleAfterRejoin.contains { $0.id == explicitRetention.root.id })
        _ = try await lease2.runtime.reconcileRoots([repoA.path])

        // Release final viewport WITHOUT manually detaching headlessViewport's presentation first:
        // tearDown() must clear lingering presentation markers so repoA unloads, while keeping retained repoB.
        _ = await registry.release(viewportID: headlessViewport)
        let rootsAfterFinalRelease = await store.rootRefs()
        XCTAssertEqual(rootsAfterFinalRelease.map(\.id), [explicitRetention.root.id])

        // Releasing and pruning the explicit retention unloads repoB cleanly.
        await store.releaseRootRetention(explicitRetention.retention)
        await store.pruneUnretainedDeferredRoots(ids: [explicitRetention.root.id])
        let rootsAfterRetentionRelease = await store.rootRefs()
        XCTAssertTrue(rootsAfterRetentionRelease.isEmpty)
    }
}
