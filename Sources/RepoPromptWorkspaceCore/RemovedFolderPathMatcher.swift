import Foundation

/// Deterministic standardized-path matcher checking whether a path equals or lies inside
/// any removed folder path.
package struct RemovedFolderPathMatcher: Equatable, Sendable {
    package let removedFolderPaths: Set<String>

    package init(removedFolderPaths: Set<String>) {
        self.removedFolderPaths = removedFolderPaths
    }

    package func containsPathEqualToOrInsideRemovedFolder(_ standardizedPath: String) -> Bool {
        guard !removedFolderPaths.isEmpty else { return false }
        if removedFolderPaths.contains(standardizedPath) {
            return true
        }

        // Standardized paths have no trailing slash except for the root itself.
        // Search UTF-8 separators so combining characters after a slash cannot hide it.
        var current = standardizedPath[...]
        while let separator = current.utf8.lastIndex(of: 0x2F) {
            if separator == current.startIndex {
                return removedFolderPaths.contains("/")
            }
            current = current[..<separator]
            if removedFolderPaths.contains(String(current)) {
                return true
            }
        }
        return false
    }
}
