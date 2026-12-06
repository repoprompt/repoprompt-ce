import Foundation
import RepoPromptFoundation
import RepoPromptWorkspaceCore

/// Pure scope-filtering, discriminator, and selector-normalization policy for workspace catalogs.
package enum WorkspaceCatalogScopePolicy {
    package static let catalogGenerationScopes: [WorkspaceLookupRootScope] = [
        .visibleWorkspace,
        .visibleWorkspacePlusGitData,
        .allLoaded,
        .allLoadedExcludingGitData
    ]

    package static func scopeDiscriminator(_ scope: WorkspaceLookupRootScope) -> UInt64 {
        switch scope {
        case .visibleWorkspace:
            return 0
        case .visibleWorkspacePlusGitData:
            return 1
        case .allLoaded:
            return 2
        case .allLoadedExcludingGitData:
            return 3
        case let .sessionBoundWorkspace(canonicalRootPaths, physicalRootPaths):
            var hasher = Hasher()
            hasher.combine("sessionBoundWorkspace")
            hasher.combine(normalizedSessionSelectorPaths(canonicalRootPaths).sorted())
            hasher.combine(normalizedSessionSelectorPaths(physicalRootPaths).sorted())
            return UInt64(bitPattern: Int64(hasher.finalize()))
        case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, includesGitData):
            var hasher = Hasher()
            hasher.combine(includesGitData)
            hasher.combine("validatedSessionBoundWorkspace")
            hasher.combine(canonicalRoots.sorted { $0.id.uuidString < $1.id.uuidString })
            hasher.combine(physicalRoots.sorted { $0.id.uuidString < $1.id.uuidString })
            return UInt64(bitPattern: Int64(hasher.finalize()))
        }
    }

    package static func scopeIncludesAnyRootKind(
        _ scope: WorkspaceLookupRootScope,
        _ kinds: Set<WorkspaceRootKind>
    ) -> Bool {
        switch scope {
        case .visibleWorkspace:
            kinds.contains(.primaryWorkspace)
        case .visibleWorkspacePlusGitData:
            kinds.contains(.primaryWorkspace) || kinds.contains(.workspaceGitData)
        case .allLoaded:
            true
        case .allLoadedExcludingGitData:
            kinds.contains { $0 != .workspaceGitData }
        case .sessionBoundWorkspace:
            kinds.contains(.primaryWorkspace) || kinds.contains(.sessionWorktree)
        case let .validatedSessionBoundWorkspace(_, _, includesGitData):
            kinds.contains(.primaryWorkspace) || kinds.contains(.sessionWorktree)
                || (includesGitData && kinds.contains(.workspaceGitData))
        }
    }

    package static func normalizedSessionSelectorPaths(_ paths: Set<String>) -> Set<String> {
        Set(paths.map { StandardizedPath.absolute(($0 as NSString).expandingTildeInPath) })
    }

    package static func normalizeUserInputPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return (expanded as NSString).standardizingPath
    }

    package static func rootsMatchingScope(
        _ scope: WorkspaceLookupRootScope,
        allRoots: [WorkspaceRootRecord],
        isDetachedRetainedRoot: (UUID) -> Bool
    ) -> [WorkspaceRootRecord] {
        switch scope {
        case .visibleWorkspace:
            return allRoots.filter { $0.kind == .primaryWorkspace && !isDetachedRetainedRoot($0.id) }
        case .visibleWorkspacePlusGitData:
            return allRoots.filter { ($0.kind == .primaryWorkspace || $0.kind == .workspaceGitData) && !isDetachedRetainedRoot($0.id) }
        case .allLoaded:
            return allRoots
        case .allLoadedExcludingGitData:
            return allRoots.filter { $0.kind != .workspaceGitData }
        case let .sessionBoundWorkspace(canonicalRootPaths, physicalRootPaths):
            let normalizedCanonicalRootPaths = normalizedSessionSelectorPaths(canonicalRootPaths)
            let normalizedPhysicalRootPaths = normalizedSessionSelectorPaths(physicalRootPaths)
            return allRoots.filter { root in
                switch root.kind {
                case .primaryWorkspace:
                    normalizedCanonicalRootPaths.contains(root.standardizedFullPath)
                case .sessionWorktree:
                    normalizedPhysicalRootPaths.contains(root.standardizedFullPath)
                case .workspaceGitData, .supplementalSystem:
                    false
                }
            }
        case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, includesGitData):
            guard case let .valid(selector) = WorkspaceLookupRootSelectorValidator.validate(
                canonicalRoots: canonicalRoots,
                physicalRoots: physicalRoots
            ) else { return [] }
            return allRoots.filter { root in
                switch root.kind {
                case .primaryWorkspace:
                    selector.canonicalRootPathsByID[root.id] == root.standardizedFullPath
                case .sessionWorktree:
                    selector.physicalRootPathsByID[root.id] == root.standardizedFullPath
                case .workspaceGitData:
                    includesGitData && !canonicalRoots.isEmpty && physicalRoots.isEmpty
                case .supplementalSystem:
                    false
                }
            }
        }
    }
}
