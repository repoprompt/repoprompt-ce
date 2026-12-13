import Foundation
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceCore

/// One process-owned workspace runtime keyed by `workspaceID`.
///
/// Shared identically by GUI windows, headless MCP/Remote sessions, and independent
/// Agent hosts so multiple viewports viewing the same workspace reuse a single
/// `WorkspaceFileContextStore`, FSEvents watchers, CodeMap caches, and `WorkspaceSearchService`
/// instead of duplicating indexing per window.
package final class WorkspaceRuntime: Sendable {
    package let workspaceID: UUID
    package let lifecycleGeneration: UInt64
    package let fileContextStore: WorkspaceFileContextStore
    package let searchService: WorkspaceSearchService

    private let rootCoordinator: RootCoordinator

    package init(
        workspaceID: UUID,
        lifecycleGeneration: UInt64,
        fileContextStore: WorkspaceFileContextStore,
        searchService: WorkspaceSearchService = WorkspaceSearchService()
    ) {
        self.workspaceID = workspaceID
        self.lifecycleGeneration = lifecycleGeneration
        self.fileContextStore = fileContextStore
        self.searchService = searchService
        rootCoordinator = RootCoordinator(
            fileContextStore: fileContextStore,
            searchService: searchService
        )
    }

    package static let defaultFileSystemSettings = FileSystemSettingsSnapshot(
        respectRepoIgnore: true,
        respectCursorignore: false,
        globalIgnoreDefaults: "",
        enableHierarchicalIgnores: true,
        skipSymlinks: false,
        showEmptyFolders: true
    )

    /// Ensures every canonical root path in `paths` is loaded and retained once on the shared
    /// `WorkspaceFileContextStore`, and keeps `searchService` fresh against the store.
    /// Concurrent or repeated calls for already-loaded paths deduplicate cleanly.
    @discardableResult
    package func ensureRootsLoaded(
        _ paths: [String],
        fileSystemSettings: FileSystemSettingsSnapshot = WorkspaceRuntime.defaultFileSystemSettings
    ) async throws -> [UUID] {
        try await rootCoordinator.ensureRootsLoaded(paths, fileSystemSettings: fileSystemSettings)
    }

    /// Reconciles the runtime's retained roots to match `paths`: loads any newly added folders
    /// and releases retentions for removed folders without disturbing still-present roots.
    @discardableResult
    package func reconcileRoots(
        _ paths: [String],
        fileSystemSettings: FileSystemSettingsSnapshot = WorkspaceRuntime.defaultFileSystemSettings
    ) async throws -> [UUID] {
        try await rootCoordinator.reconcileRoots(paths, fileSystemSettings: fileSystemSettings)
    }

    /// Currently retained canonical root paths on this shared runtime.
    package func retainedRootPaths() async -> [String] {
        await rootCoordinator.retainedRootPaths()
    }

    /// Number of distinct primary root loads executed by this runtime (useful for verifying
    /// multi-window deduplication).
    package func primaryRootLoadCount() async -> Int {
        await rootCoordinator.primaryRootLoadCount()
    }

    /// Detaches any root presentations held by `viewportID` without disturbing peer viewports
    /// or explicit root retentions.
    package func detachViewport(_ viewportID: DomainWorkspaceViewportID) async {
        await fileContextStore.detachAllRootPresentations(viewportID: viewportID)
    }

    /// Releases every retained root and resets the shared search service.
    /// Invoked by `WorkspaceRuntimeRegistry` only after the last viewport detaches.
    func tearDown() async {
        await rootCoordinator.tearDown()
    }
}

private extension WorkspaceRuntime {
    actor RootCoordinator {
        private struct RetainedRoot {
            let canonicalPath: String
            let rootID: UUID
            let retention: WorkspaceFileContextStore.RootRetention
        }

        private let fileContextStore: WorkspaceFileContextStore
        private let searchService: WorkspaceSearchService
        private var retainedByCanonicalPath: [String: RetainedRoot] = [:]
        private var orderedCanonicalPaths: [String] = []
        private var isSearchKeepingFresh = false
        private var loadCount = 0
        private var isTornDown = false

        init(
            fileContextStore: WorkspaceFileContextStore,
            searchService: WorkspaceSearchService
        ) {
            self.fileContextStore = fileContextStore
            self.searchService = searchService
        }

        func ensureRootsLoaded(
            _ paths: [String],
            fileSystemSettings: FileSystemSettingsSnapshot
        ) async throws -> [UUID] {
            guard !isTornDown else { throw CancellationError() }
            let canonicalPaths = deduplicatedCanonicalPaths(paths)
            var rootIDs: [UUID] = []
            for canonicalPath in canonicalPaths {
                try Task.checkCancellation()
                guard !isTornDown else { throw CancellationError() }
                if let existing = retainedByCanonicalPath[canonicalPath] {
                    rootIDs.append(existing.rootID)
                    continue
                }
                let loaded = try await fileContextStore.loadOrJoinAndRetainPrimaryRoot(
                    path: canonicalPath,
                    fileSystemSettings: fileSystemSettings,
                    restorePresentation: true
                )
                if isTornDown {
                    await fileContextStore.releaseRootRetention(loaded.retention)
                    throw CancellationError()
                }
                if let existing = retainedByCanonicalPath[canonicalPath] {
                    // Another concurrent caller populated this path while we were suspended.
                    await fileContextStore.releaseRootRetention(loaded.retention)
                    rootIDs.append(existing.rootID)
                } else {
                    retainedByCanonicalPath[canonicalPath] = RetainedRoot(
                        canonicalPath: canonicalPath,
                        rootID: loaded.root.id,
                        retention: loaded.retention
                    )
                    if !orderedCanonicalPaths.contains(canonicalPath) {
                        orderedCanonicalPaths.append(canonicalPath)
                    }
                    loadCount += 1
                    rootIDs.append(loaded.root.id)
                }
            }

            if !isSearchKeepingFresh, !retainedByCanonicalPath.isEmpty {
                await searchService.startKeepingFresh(with: fileContextStore, rootScope: .visibleWorkspace, reuseActiveBinding: true)
                isSearchKeepingFresh = true
            }
            return rootIDs
        }

        func reconcileRoots(
            _ paths: [String],
            fileSystemSettings: FileSystemSettingsSnapshot
        ) async throws -> [UUID] {
            guard !isTornDown else { throw CancellationError() }
            let targetPaths = deduplicatedCanonicalPaths(paths)
            let targetSet = Set(targetPaths)

            let removedPaths = orderedCanonicalPaths.filter { !targetSet.contains($0) }
            var removedRootIDs: [UUID] = []
            for removedPath in removedPaths {
                if let retained = retainedByCanonicalPath.removeValue(forKey: removedPath) {
                    await fileContextStore.releaseRootRetention(retained.retention)
                    removedRootIDs.append(retained.rootID)
                }
            }
            if !removedRootIDs.isEmpty {
                await fileContextStore.detachRootPresentations(ids: removedRootIDs)
            }
            orderedCanonicalPaths = orderedCanonicalPaths.filter { targetSet.contains($0) }

            let rootIDs = try await ensureRootsLoaded(targetPaths, fileSystemSettings: fileSystemSettings)
            orderedCanonicalPaths = targetPaths.filter { retainedByCanonicalPath[$0] != nil }
            if retainedByCanonicalPath.isEmpty, isSearchKeepingFresh {
                await searchService.reset()
                isSearchKeepingFresh = false
            }
            return rootIDs
        }

        func retainedRootPaths() -> [String] {
            orderedCanonicalPaths
        }

        func primaryRootLoadCount() -> Int {
            loadCount
        }

        func tearDown() async {
            guard !isTornDown else { return }
            isTornDown = true
            let retained = Array(retainedByCanonicalPath.values)
            retainedByCanonicalPath.removeAll()
            orderedCanonicalPaths.removeAll()
            isSearchKeepingFresh = false
            await searchService.reset()
            for entry in retained {
                await fileContextStore.releaseRootRetention(entry.retention)
            }
            // Root presentations and host file leases may also have loaded roots.
            // Teardown runs only after the last viewport detaches from the registry, so clear
            // any lingering viewport markers while still honoring outstanding explicit read leases.
            let rootIDs = await fileContextStore.roots().map(\.id)
            await fileContextStore.detachRootPresentations(ids: rootIDs, clearAllViewports: true)
        }

        private func deduplicatedCanonicalPaths(_ paths: [String]) -> [String] {
            var seen: Set<String> = []
            var result: [String] = []
            for path in paths {
                let canonical = StandardizedPath.canonicalWorkspaceRootPath(path)
                    ?? URL(fileURLWithPath: path).standardizedFileURL.path
                if seen.insert(canonical).inserted {
                    result.append(canonical)
                }
            }
            return result
        }
    }
}
