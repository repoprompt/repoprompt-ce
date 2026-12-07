import Foundation
import RepoPromptWorkspaceCore

package enum WorkspaceCheckoutSearchIndexRefreshBehavior: Equatable {
    case noLoadedRoot
    case rebuiltSharedVisibleWorkspace
    case skippedSharedVisibleWorkspaceForSessionWorktree
}

package struct WorkspaceCheckoutRefreshResult: Equatable {
    package let requestedRootPath: String
    package let refreshedRootIDs: [UUID]
    package let refreshedRootPaths: [String]
    /// Generation from rebuilding the shared visible search index. Nil is expected for
    /// session-worktree-only refreshes; scoped session search reads the fresh store catalog directly.
    package let searchIndexedGeneration: UInt64?
    package let searchIndexRefreshBehavior: WorkspaceCheckoutSearchIndexRefreshBehavior
    package let pathLookupGeneration: UInt64?

    package var didRefreshLoadedRoot: Bool {
        !refreshedRootIDs.isEmpty
    }

    package init(
        requestedRootPath: String,
        refreshedRootIDs: [UUID],
        refreshedRootPaths: [String],
        searchIndexedGeneration: UInt64?,
        searchIndexRefreshBehavior: WorkspaceCheckoutSearchIndexRefreshBehavior,
        pathLookupGeneration: UInt64?
    ) {
        self.requestedRootPath = requestedRootPath
        self.refreshedRootIDs = refreshedRootIDs
        self.refreshedRootPaths = refreshedRootPaths
        self.searchIndexedGeneration = searchIndexedGeneration
        self.searchIndexRefreshBehavior = searchIndexRefreshBehavior
        self.pathLookupGeneration = pathLookupGeneration
    }
}

/// Coordinates workspace catalog, search, path, and codemap authority after an in-app checkout mutation.
///
/// This intentionally lives in the workspace layer. Git status code mutates Git and refreshes branch
/// summaries; Agent Mode only asks for this seam after a successful in-app checkout switch.
package struct WorkspaceCheckoutRefreshService {
    package let store: WorkspaceFileContextStore
    package let searchService: WorkspaceSearchService

    package func refreshAfterCheckoutMutation(rootPath rawRootPath: String) async -> WorkspaceCheckoutRefreshResult {
        let standardizedRootPath = StandardizedPath.absolute(rawRootPath)
        let loadedRoots = await store.rootRecords(forRootFolderPaths: [standardizedRootPath], includeSystemRoots: true)
        guard !loadedRoots.isEmpty else {
            _ = await store.awaitAppliedIngressForExplicitRequest(
                userPath: standardizedRootPath,
                fallbackScope: .visibleWorkspace
            )
            return WorkspaceCheckoutRefreshResult(
                requestedRootPath: standardizedRootPath,
                refreshedRootIDs: [],
                refreshedRootPaths: [],
                searchIndexedGeneration: nil,
                searchIndexRefreshBehavior: .noLoadedRoot,
                pathLookupGeneration: nil
            )
        }

        let rootScope = await narrowRootScope(for: loadedRoots)
        let loadedRootIDs = loadedRoots.map(\.id)
        await store.fenceCodemapAuthorityForCheckoutMutation(rootIDs: loadedRootIDs)
        _ = await store.awaitAppliedIngress(rootScope: rootScope)
        for rootID in loadedRootIDs {
            await store.reconcileLoadedRootCatalogWithDisk(rootID: rootID)
        }
        async let warmedGeneration = store.warmPathLookupIndexes(rootScope: rootScope)
        async let indexedResult = rebuildSharedVisibleSearchIndexIfNeeded(affectedRoots: loadedRoots)

        let searchIndexResult = await indexedResult
        let pathLookupGeneration = await warmedGeneration
        return WorkspaceCheckoutRefreshResult(
            requestedRootPath: standardizedRootPath,
            refreshedRootIDs: loadedRoots.map(\.id),
            refreshedRootPaths: loadedRoots.map(\.standardizedFullPath),
            searchIndexedGeneration: searchIndexResult.generation,
            searchIndexRefreshBehavior: searchIndexResult.behavior,
            pathLookupGeneration: pathLookupGeneration
        )
    }

    private func rebuildSharedVisibleSearchIndexIfNeeded(
        affectedRoots: [WorkspaceRootRecord]
    ) async -> (generation: UInt64?, behavior: WorkspaceCheckoutSearchIndexRefreshBehavior) {
        guard affectedRoots.contains(where: { $0.kind == .primaryWorkspace }) else {
            return (nil, .skippedSharedVisibleWorkspaceForSessionWorktree)
        }
        let snapshot = await store.searchCatalogSnapshot(rootScope: .visibleWorkspace)
        let generation = await searchService.rebuildIndex(from: snapshot)
        return (generation, .rebuiltSharedVisibleWorkspace)
    }

    private func narrowRootScope(for targetRoots: [WorkspaceRootRecord]) async -> WorkspaceLookupRootScope {
        let allRoots = await store.roots()
        let targetRootIDs = Set(targetRoots.map(\.id))
        let targetPrimaryRootPaths = Set(
            allRoots.compactMap { root -> String? in
                guard root.kind == .primaryWorkspace, targetRootIDs.contains(root.id) else { return nil }
                return root.standardizedFullPath
            }
        )
        let targetSessionWorktreePaths = Set(
            targetRoots.compactMap { root -> String? in
                guard root.kind == .sessionWorktree else { return nil }
                return root.standardizedFullPath
            }
        )
        return .sessionBoundWorkspace(
            canonicalRootPaths: targetPrimaryRootPaths,
            physicalRootPaths: targetSessionWorktreePaths
        )
    }

    package init(
        store: WorkspaceFileContextStore,
        searchService: WorkspaceSearchService
    ) {
        self.store = store
        self.searchService = searchService
    }
}
