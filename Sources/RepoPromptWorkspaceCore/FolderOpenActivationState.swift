import Foundation

/// Captured before resolution can publish metadata without hydrating the active file tree.
package struct FolderOpenActivationState: Equatable, Sendable {
    package let workspaceID: UUID?
    package let declaredRoots: WorkspaceRootSetKey
    package let loadedRoots: WorkspaceRootSetKey

    package init(
        workspaceID: UUID?,
        declaredRoots: WorkspaceRootSetKey,
        loadedRoots: WorkspaceRootSetKey
    ) {
        self.workspaceID = workspaceID
        self.declaredRoots = declaredRoots
        self.loadedRoots = loadedRoots
    }

    package func contains(_ expectedRoot: WorkspaceRootSetKey) -> Bool {
        guard !expectedRoot.isEmpty else { return false }
        return declaredRoots.normalizedPaths.contains { WorkspaceRootSetKey(paths: [$0]) == expectedRoot }
            && loadedRoots.normalizedPaths.contains { WorkspaceRootSetKey(paths: [$0]) == expectedRoot }
    }
}
