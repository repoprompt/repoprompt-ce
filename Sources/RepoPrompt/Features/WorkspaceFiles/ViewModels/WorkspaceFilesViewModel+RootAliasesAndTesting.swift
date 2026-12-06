import AppKit
import Combine
import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
#if DEBUG || EDIT_FLOW_PERF
    import os
#endif

@MainActor
extension WorkspaceFilesViewModel {
    private func resolveExactExistingFileForToolEdit(atPath path: String) -> FileViewModel? {
        let normalized = normalizeUserInputPath(path).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let standardized = (normalized as NSString).standardizingPath

        if let issue = exactPathResolutionIssue(for: standardized, kind: .file) {
            switch issue {
            case .ambiguousAlias, .ambiguousRootMatch:
                return nil
            default:
                break
            }
        }

        if standardized.hasPrefix("/") {
            if let exact = fileHierarchyIndex.filesByFullPath[standardized] {
                return exact
            }
            if let aliasResolution = resolveLeadingSlashRootAlias(from: standardized, requireRemainder: false) {
                switch aliasResolution {
                case let .prefixed(root, _, remainder):
                    let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
                    return fileHierarchyIndex.filesByFullPath[abs]
                case .bareRoot, .ambiguous, .notAliasPrefixed:
                    return nil
                }
            }
            return nil
        }

        switch resolveVisibleRootAlias(standardized, requireRemainder: true, disambiguateRealSubpath: false) {
        case let .prefixed(root, _, remainder):
            let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
            if let exact = fileHierarchyIndex.filesByFullPath[abs] {
                return exact
            }
            let literalMatches = literalRelativeFileMatches(for: standardized)
            return literalMatches.count == 1 ? literalMatches.first : nil
        case .ambiguous:
            return nil
        case .notAliasPrefixed, .bareRoot:
            break
        }

        let literalMatches = literalRelativeFileMatches(for: standardized)
        return literalMatches.count == 1 ? literalMatches.first : nil
    }

    @MainActor
    func fileExistsStrictly(atPath path: String) async -> Bool {
        await resolveExistingFileForToolEdit(atPath: path) != nil
    }

    @MainActor
    func resolveExistingFileForToolEdit(atPath path: String) async -> FileViewModel? {
        if let exact = resolveExactExistingFileForToolEdit(atPath: path) {
            return exact
        }
        return await materializeFileForUserInput(path, profile: .moveSourceExact)
    }

    /// Finds a file view-model for the given path.
    ///
    /// This method now uses the bulk findFiles implementation for consistency.
    /// When a rootIdentifier is provided, it tries to construct an absolute path
    /// for more efficient lookup before falling back to the general search.
    ///
    /// - Parameters:
    ///   - relativePath: A relative **or** absolute path supplied by the caller.
    ///   - rootIdentifier: Optional UUID constraining the search to one repo
    ///                     root.  Pass `nil` for the old global behaviour.
    /// - Returns: The `FileViewModel` if found; otherwise `nil`.
    @MainActor
    func findFile(atPath relativePath: String, rootIdentifier: UUID?) async -> FileViewModel? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // If we have a root identifier and a relative path, try to construct the absolute path first
        if let rootID = rootIdentifier, !trimmed.hasPrefix("/") {
            if let root = rootFolders.first(where: { $0.id == rootID }) {
                // Construct absolute path for this specific root
                let absolutePath = (root.fullPath as NSString).appendingPathComponent(trimmed)

                // Try finding with the absolute path first (more efficient)
                let results = await findFiles(atPaths: [absolutePath], profile: .mcpRead)
                if let fileVM = results[absolutePath] {
                    return fileVM
                }
            }
        }

        // Fall back to regular search
        let results = await findFiles(atPaths: [relativePath], profile: .mcpRead)
        guard let fileVM = results[relativePath] else { return nil }

        // If a root identifier is specified, ensure the file belongs to that root
        if let rootID = rootIdentifier {
            return fileVM.rootIdentifier == rootID ? fileVM : nil
        }

        return fileVM
    }

    func removeFile(atRelativePath relativePath: String) {
        let standardizedRel = (relativePath as NSString).standardizingPath
        for absPath in absolutePathCandidates(forRelativePath: standardizedRel) {
            if let removedFile = fileHierarchyIndex.removeFile(forKey: absPath) {
                removeFileFromParentChildrenArray(removedFile)
                return
            }
        }
        print("failed to remove file \(relativePath)")
    }

    func parentDirectory(of relativePath: String) -> String {
        guard let slashIndex = relativePath.lastIndex(of: "/") else {
            return ""
        }
        return String(relativePath[..<slashIndex])
    }

    /// Remove the file VM from its parent’s children array, using full paths instead of relative paths.
    func removeFileFromParentChildrenArray(_ fileVM: FileViewModel) {
        pruneRemovedFilesFromSelectionAndCodemap([fileVM])

        // Compute the parent folder's absolute path
        let parentFullPath = (fileVM.fullPath as NSString).deletingLastPathComponent
        let standardizedParent = (parentFullPath as NSString).standardizingPath

        // Look up the parent FolderViewModel by absolute path
        if let parentFolder = fileHierarchyIndex.foldersByFullPath[standardizedParent] {
            parentFolder.removeFile(fileVM)
            return
        }

        // Fallback: if the FileViewModel still has a parentFolder reference, use it
        if let directParent = fileVM.parentFolder {
            directParent.removeFile(fileVM)
            return
        }

        // Improved last resort: reconstruct chain if the parent VM is missing, then retry
        if let owningRoot = rootFolders.first(where: { standardizedParent.isDescendant(of: $0.standardizedFullPath) }) {
            let relParent = String(standardizedParent.dropFirst(owningRoot.standardizedFullPath.count).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            if !relParent.isEmpty {
                createMissingParentFolder(parentPath: relParent, under: owningRoot)
                if let parentFolder = fileHierarchyIndex.foldersByFullPath[standardizedParent] {
                    parentFolder.removeFile(fileVM)
                    return
                }
            }
        }

        // Fallback: nothing to do
    }

    private func updateParentFoldersAfterRemoval(_ folder: FolderViewModel) {
        var visitedFolderIDs = Set<UUID>()
        var current: FolderViewModel? = folder
        while let folderVM = current, visitedFolderIDs.insert(folderVM.id).inserted {
            folderVM.updateCheckboxStateImmediately()
            current = findParentFolder(for: folderVM)
        }
    }

    func findParentFolder(for folder: FolderViewModel) -> FolderViewModel? {
        for rootFolder in rootFolders {
            if let parent = findParentFolderRecursive(rootFolder, folder) {
                return parent
            }
        }
        return nil
    }

    private func findParentFolderRecursive(_ currentFolder: FolderViewModel, _ targetFolder: FolderViewModel) -> FolderViewModel? {
        var visitedFolderIDs = Set<UUID>()
        var stack: [FolderViewModel] = [currentFolder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            for child in current.children {
                if case let .folder(childFolder) = child {
                    if childFolder.id == targetFolder.id {
                        return current
                    }
                    stack.append(childFolder)
                }
            }
        }
        return nil
    }

    func findParentFolder(forRelativePath relativePath: String) -> FolderViewModel? {
        let components = relativePath.split(separator: "/")
        guard components.count > 1 else { return nil }

        let parentPath = components.dropLast().joined(separator: "/")

        for rootFolder in rootFolders {
            if let folder = findFolderRecursive(in: rootFolder, relativePath: parentPath) {
                return folder
            }
        }
        return nil
    }

    func isFolderAlreadyLoaded(_ url: URL) -> Bool {
        let standardizedPath = (url.path as NSString).standardizingPath
        return rootFolders.contains { $0.standardizedFullPath == standardizedPath }
    }

    func expandAllChildren(of folder: FolderViewModel) {
        setExpandedStateRecursively(folder, expanded: true)
    }

    func collapseAllChildren(of folder: FolderViewModel) {
        setExpandedStateRecursively(folder, expanded: false)
    }

    /// Reorder root folders to match the desired order from workspace configuration.
    @MainActor
    @discardableResult
    func reorderRootFolders(to desiredOrder: [String]) -> Bool {
        let canonical: (String) -> String = { (($0 as NSString).standardizingPath).lowercased() }
        let systemRoots = orderedSystemRoots(rootFolders.filter(\.isSystemRoot))
        var userRoots = rootFolders.filter { !$0.isSystemRoot }

        var seen = Set<String>()
        var desiredCanonicalOrder: [String] = []
        for path in desiredOrder {
            let key = canonical(path)
            if seen.insert(key).inserted {
                desiredCanonicalOrder.append(key)
            }
        }

        var indexByCanonical: [String: Int] = [:]
        for (idx, key) in desiredCanonicalOrder.enumerated() {
            indexByCanonical[key] = idx
        }

        var originalIndex: [String: Int] = [:]
        for (idx, folder) in userRoots.enumerated() {
            let key = canonical(folder.fullPath)
            if originalIndex[key] == nil {
                originalIndex[key] = idx
            }
        }

        userRoots.sort { a, b in
            let aKey = canonical(a.fullPath)
            let bKey = canonical(b.fullPath)
            let aFound = indexByCanonical[aKey] != nil
            let bFound = indexByCanonical[bKey] != nil
            if aFound != bFound { return aFound }
            let ai = indexByCanonical[aKey] ?? Int.max
            let bi = indexByCanonical[bKey] ?? Int.max
            if ai != bi { return ai < bi }
            let ao = originalIndex[aKey] ?? Int.max
            let bo = originalIndex[bKey] ?? Int.max
            return ao < bo
        }
        let reorderedRoots = userRoots + systemRoots
        guard rootFolders.map(\.id) != reorderedRoots.map(\.id) else { return false }
        replaceRootFolders(reorderedRoots)
        publishRootShellProjectionsChanged()
        return true
    }

    /// Keep _git_data pinned to the end of system roots (stable order for others).
    private func orderedSystemRoots(_ roots: [FolderViewModel]) -> [FolderViewModel] {
        guard !roots.isEmpty else { return roots }
        let gitDataRoots = roots.filter { $0.name == "_git_data" }
        guard !gitDataRoots.isEmpty else { return roots }
        let otherRoots = roots.filter { $0.name != "_git_data" }
        return otherRoots + gitDataRoots
    }

    /// Helper used by expand/collapse "all" operations.
    private func setExpandedStateRecursively(_ folder: FolderViewModel, expanded: Bool) {
        // Recurse into children first so we don't lose references if the parent prunes `subfolders` on collapse.
        var visitedFolderIDs = Set<UUID>()
        var stack: [(FolderViewModel, Bool)] = [(folder, false)]
        while let (current, didVisitChildren) = stack.popLast() {
            if didVisitChildren {
                current.setExpanded(expanded)
                continue
            }
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            stack.append((current, true))
            let children = current.subfolders
            for sub in children {
                stack.append((sub, false))
            }
        }
    }

    func refreshRootFolderState() {
        for rootFolder in rootFolders {
            _ = updateFolderStateRecursive(rootFolder)
        }
    }

    private func removeEmptyFolders(in folder: FolderViewModel, allowSorting: Bool = true) {
        if !showEmptyFolders {
            let isRoot = rootFolders.contains { $0.id == folder.id }
            let removed = folder.removeEmptyFoldersRecursively(isRoot: isRoot, allowSorting: allowSorting)

            // Cancel expansion tracking per removed folder VM *before* removing from index
            for (fullPath, _) in removed {
                let standardizedFull = (fullPath as NSString).standardizingPath
                if let vm = fileHierarchyIndex.foldersByFullPath[standardizedFull] {
                    unregisterExpansionTracking(for: vm) // Avoid leaks & stale expansion cache
                }
                fileHierarchyIndex.removeFolder(forKey: standardizedFull, expectedRootKey: folder.rootPath)
            }
        }
    }

    func normalizeUserInputPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return trimmed
        }
        // Expand tilde for home-directory absolute shorthand
        let expanded = (trimmed as NSString).expandingTildeInPath
        // For relative paths, standardize separators, ".", "..", etc.
        return (expanded as NSString).standardizingPath
    }

    /// Stable key for root folders/services - avoids URL key instability issues.
    /// Uses pure string normalization to match `FolderViewModel.standardizedFullPath` exactly.
    /// - Expands "~"
    /// - Standardizes ".", "..", duplicate slashes
    /// - Strips trailing "/" (except for "/")
    func rootKey(forPath path: String) -> RootKey {
        // Use same normalization as standardizedFullPath to ensure key matches
        var trimmed = (normalizeUserInputPath(path) as NSString).standardizingPath
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    // MARK: - Root Alias Resolution

    enum RootAliasResolutionError: LocalizedError {
        case issue(PathResolutionIssue)

        var errorDescription: String? {
            switch self {
            case let .issue(issue):
                PathResolutionIssueRenderer.message(for: issue)
            }
        }
    }

    enum VisibleAliasResolution {
        case notAliasPrefixed
        case resolved(String)
        case ambiguous(alias: String, matchingRoots: [String])
    }

    struct VisibleRootSnapshot: Hashable {
        let id: UUID
        let name: String
        let fullPath: String
        let standardizedFullPath: String
    }

    struct FolderInputResolution {
        let files: [FileViewModel]
        let handled: Bool
        let displayPath: String?
        let issue: PathResolutionIssue?
    }

    struct ExternalReadableFile: Equatable {
        let absolutePath: String
        let displayPath: String
    }

    struct ExplicitSystemPathResolution {
        let root: FolderViewModel
        let standardizedAbsolutePath: String
        let standardizedRelativePath: String
    }

    enum ReadableFileHandle {
        case workspace(FileViewModel)
        case external(ExternalReadableFile)
    }

    enum RootAliasPrefixCheck {
        case notPrefixed
        case uniqueRoot(root: VisibleRootSnapshot, alias: String)
        case ambiguous(alias: String, matchingRoots: [String])
    }

    func visibleWorkspaceRoots() -> [WorkspaceRootRef] {
        visibleRootFolders.map { WorkspaceRootRef(id: $0.id, name: $0.name, fullPath: $0.fullPath) }
    }

    func allWorkspaceRoots() -> [WorkspaceRootRef] {
        rootFolders.map { WorkspaceRootRef(id: $0.id, name: $0.name, fullPath: $0.fullPath) }
    }

    private func supplementalSystemRoots() -> [FolderViewModel] {
        rootFolders.filter(\.isSystemRoot)
    }

    private func gitDataRootFolders() -> [FolderViewModel] {
        supplementalSystemRoots().filter { $0.name == "_git_data" }
    }

    func roots(in scope: LookupRootScope) -> [FolderViewModel] {
        switch scope {
        case .visibleWorkspace:
            return visibleRootFolders
        case .visibleWorkspacePlusGitData:
            return visibleRootFolders + gitDataRootFolders()
        case .allLoaded:
            return rootFolders
        case .allLoadedExcludingGitData:
            let gitDataRootIDs = Set(gitDataRootFolders().map(\.id))
            return rootFolders.filter { !gitDataRootIDs.contains($0.id) }
        case let .sessionBoundWorkspace(canonicalRootPaths, physicalRootPaths):
            return rootFolders.filter { root in
                if physicalRootPaths.contains(root.standardizedFullPath) { return true }
                return visibleRootFolders.contains(where: { $0.id == root.id })
                    && canonicalRootPaths.contains(root.standardizedFullPath)
            }
        case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, includesGitData):
            guard case let .valid(selector) = WorkspaceLookupRootSelectorValidator.validate(
                canonicalRoots: canonicalRoots,
                physicalRoots: physicalRoots
            ) else { return [] }
            return rootFolders.filter { root in
                selector.canonicalRootPathsByID[root.id] == root.standardizedFullPath
                    || selector.physicalRootPathsByID[root.id] == root.standardizedFullPath
                    || (
                        includesGitData && !canonicalRoots.isEmpty && physicalRoots.isEmpty
                            && gitDataRootFolders().contains { $0.id == root.id }
                    )
            }
        }
    }

    func allowedRootPaths(in scope: LookupRootScope) -> Set<String> {
        Set(roots(in: scope).map(\.standardizedFullPath))
    }

    private func lookupRootScope(for profile: PathLocateProfile) -> LookupRootScope {
        switch profile {
        case .mcpRead, .mcpSelection, .mcpSearchScope:
            .visibleWorkspace
        case .uiAssisted, .moveSourceExact, .createBestEffort, .createRequireUnambiguous:
            .allLoaded
        }
    }

    func effectiveLookupRootScope(
        for profile: PathLocateProfile,
        override: LookupRootScope?
    ) -> LookupRootScope {
        override ?? lookupRootScope(for: profile)
    }

    func allowsExplicitSystemPathResolution(for profile: PathLocateProfile) -> Bool {
        switch profile {
        case .mcpSelection:
            true
        case .mcpRead, .mcpSearchScope, .uiAssisted, .moveSourceExact, .createBestEffort, .createRequireUnambiguous:
            false
        }
    }

    private func visibleRootSnapshot(_ root: WorkspaceRootRef) -> VisibleRootSnapshot {
        VisibleRootSnapshot(
            id: root.id,
            name: root.name,
            fullPath: root.fullPath,
            standardizedFullPath: root.standardizedFullPath
        )
    }

    private func workspaceRootRef(for root: FolderViewModel) -> WorkspaceRootRef {
        WorkspaceRootRef(id: root.id, name: root.name, fullPath: root.fullPath)
    }

    private func visibleWorkspaceRoot(forStandardizedFullPath path: String) -> WorkspaceRootRef? {
        visibleWorkspaceRoots().first { $0.standardizedFullPath == path }
    }

    func clientDisplayPath(root: WorkspaceRootRef, relativePath: String) -> String {
        ClientPathFormatter.displayPath(root: root, relativePath: relativePath, visibleRoots: visibleWorkspaceRoots())
    }

    @MainActor
    func resolveExplicitSystemPath(_ userPath: String) -> ExplicitSystemPathResolution? {
        let normalized = normalizeUserInputPath(userPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let standardized = (normalized as NSString).standardizingPath
        let systemRoots = gitDataRootFolders()
        guard !systemRoots.isEmpty else { return nil }

        if standardized.hasPrefix("/") {
            guard let root = systemRoots
                .filter({
                    let rootPath = $0.standardizedFullPath
                    return standardized == rootPath
                        || standardized.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
                })
                .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
            else {
                return nil
            }
            return ExplicitSystemPathResolution(
                root: root,
                standardizedAbsolutePath: standardized,
                standardizedRelativePath: RelativePath.fromStandardized(
                    standardizedAbsolutePath: standardized,
                    standardizedRootPath: root.standardizedFullPath
                )
            )
        }

        let systemRootRefs = systemRoots.map(workspaceRootRef(for:))
        switch WorkspaceAliasResolver.resolve(
            userPath: standardized,
            roots: systemRootRefs,
            options: RootAliasOptions(
                requireRemainder: false,
                allowCompatibilityAlias: true,
                disambiguateRealSubpath: false
            )
        ) {
        case let .bareRoot(rootRef, _):
            guard let root = systemRoots.first(where: { $0.id == rootRef.id }) else { return nil }
            return ExplicitSystemPathResolution(
                root: root,
                standardizedAbsolutePath: root.standardizedFullPath,
                standardizedRelativePath: ""
            )
        case let .prefixed(rootRef, _, remainder):
            guard let root = systemRoots.first(where: { $0.id == rootRef.id }) else { return nil }
            return ExplicitSystemPathResolution(
                root: root,
                standardizedAbsolutePath: StandardizedPath.join(
                    standardizedRoot: root.standardizedFullPath,
                    standardizedRelativePath: remainder
                ),
                standardizedRelativePath: StandardizedPath.relative(remainder)
            )
        case .ambiguous, .notAliasPrefixed:
            return nil
        }
    }

    @MainActor
    func isExplicitSystemPath(_ userPath: String) -> Bool {
        resolveExplicitSystemPath(userPath) != nil
    }

    @MainActor
    func explicitSystemPathLocation(_ userPath: String) -> PathLocation? {
        guard let resolution = resolveExplicitSystemPath(userPath),
              existingItemKind(atAbsolutePath: resolution.standardizedAbsolutePath) != nil
        else {
            return nil
        }
        return PathLocation(
            rootPath: resolution.root.fullPath,
            correctedPath: resolution.standardizedRelativePath,
            rootIdentifier: resolution.root.id
        )
    }

    @MainActor
    func resolveExplicitSystemFile(_ userPath: String) -> FileViewModel? {
        guard let resolution = resolveExplicitSystemPath(userPath) else { return nil }
        return fileHierarchyIndex.filesByFullPath[resolution.standardizedAbsolutePath]
    }

    @MainActor
    func mcpDisplayPath(forAbsolutePath path: String) -> String {
        Self.mcpDisplayPath(
            fullPath: path,
            visibleRoots: visibleWorkspaceRoots(),
            allRoots: allWorkspaceRoots()
        )
    }

    @MainActor
    func mcpDisplayPath(for file: FileViewModel) -> String {
        mcpDisplayPath(forAbsolutePath: file.standardizedFullPath)
    }

    @MainActor
    func mcpDisplayPath(for folder: FolderViewModel) -> String {
        mcpDisplayPath(forAbsolutePath: folder.standardizedFullPath)
    }

    @MainActor
    func mcpUnresolvedDisplayPath(for userPath: String) -> String? {
        if let resolution = resolveExplicitSystemPath(userPath) {
            return mcpDisplayPath(forAbsolutePath: resolution.standardizedAbsolutePath)
        }
        return unresolvedWorkspaceDisplayPath(for: userPath)
    }

    nonisolated static func mcpDisplayPath(
        fullPath: String,
        visibleRoots: [WorkspaceRootRef],
        allRoots: [WorkspaceRootRef]
    ) -> String {
        let standardized = StandardizedPath.absolute(fullPath)
        let visibleDisplay = ClientPathFormatter.displayAbsolutePath(
            fullPath: standardized,
            visibleRoots: visibleRoots
        )
        if visibleDisplay != standardized {
            return visibleDisplay
        }

        let systemRoots = allRoots.filter { root in
            !visibleRoots.contains(root)
        }
        guard let matchingSystemRoot = systemRoots
            .filter({
                standardized == $0.standardizedFullPath
                    || standardized.hasPrefix($0.standardizedFullPath.hasSuffix("/") ? $0.standardizedFullPath : $0.standardizedFullPath + "/")
            })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        else {
            return standardized
        }
        let relative = RelativePath.fromStandardized(
            standardizedAbsolutePath: standardized,
            standardizedRootPath: matchingSystemRoot.standardizedFullPath
        )
        return relative.isEmpty ? matchingSystemRoot.name : "\(matchingSystemRoot.name)/\(relative)"
    }

    @MainActor
    func clientDisplayPath(for file: FileViewModel) -> String {
        let root = WorkspaceRootRef(id: file.rootIdentifier, name: file.rootFolderName, fullPath: file.rootFolderPath)
        return clientDisplayPath(root: root, relativePath: file.relativePath)
    }

    @MainActor
    func clientDisplayPath(for folder: FolderViewModel) -> String {
        let root = workspaceRootRef(for: folder)
        return clientDisplayPath(root: root, relativePath: folder.relativePath)
    }

    @MainActor
    func unresolvedWorkspaceDisplayPath(for userPath: String) -> String? {
        let trimmedInput = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }

        let standardized = (normalizeUserInputPath(trimmedInput) as NSString).standardizingPath
        let roots = visibleWorkspaceRoots()
        guard !roots.isEmpty else { return nil }

        func hasExistingAncestor(relativePath: String, root: WorkspaceRootRef) -> Bool {
            let standardizedRelative = (relativePath as NSString)
                .standardizingPath
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !standardizedRelative.isEmpty else { return true }

            var ancestor = ((standardizedRelative as NSString).deletingLastPathComponent as NSString)
                .standardizingPath
            while !ancestor.isEmpty, ancestor != "." {
                let absolute = ((root.standardizedFullPath as NSString).appendingPathComponent(ancestor) as NSString).standardizingPath
                if findFolderByFullPath(absolute) != nil {
                    return true
                }
                ancestor = ((ancestor as NSString).deletingLastPathComponent as NSString).standardizingPath
            }
            return false
        }

        if standardized.hasPrefix("/") {
            guard let root = roots
                .filter({ standardized == $0.standardizedFullPath || standardized.hasPrefix($0.standardizedFullPath.hasSuffix("/") ? $0.standardizedFullPath : $0.standardizedFullPath + "/") })
                .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
            else {
                return nil
            }
            let relative = RelativePath.fromStandardized(
                standardizedAbsolutePath: standardized,
                standardizedRootPath: root.standardizedFullPath
            )
            return hasExistingAncestor(relativePath: relative, root: root)
                ? clientDisplayPath(root: root, relativePath: relative)
                : nil
        }

        switch resolveVisibleRootAlias(standardized, requireRemainder: false, disambiguateRealSubpath: false) {
        case let .bareRoot(root, _):
            return clientDisplayPath(root: root, relativePath: "")
        case let .prefixed(root, _, remainder):
            return hasExistingAncestor(relativePath: remainder, root: root)
                ? clientDisplayPath(root: root, relativePath: remainder)
                : nil
        case .ambiguous, .notAliasPrefixed:
            break
        }

        guard roots.count == 1, let root = roots.first else { return nil }
        return hasExistingAncestor(relativePath: standardized, root: root)
            ? clientDisplayPath(root: root, relativePath: standardized)
            : nil
    }

    enum ExactPathLookupKind {
        case file
        case folder
        case either
    }

    @MainActor
    func literalRelativeFileMatches(for relativePath: String) -> [FileViewModel] {
        let standardizedRel = (relativePath as NSString).standardizingPath
        return visibleRootFolders.compactMap { root in
            let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(standardizedRel) as NSString).standardizingPath
            return fileHierarchyIndex.filesByFullPath[abs]
        }
    }

    @MainActor
    func literalRelativeFolderMatches(for relativePath: String) -> [FolderViewModel] {
        let standardizedRel = (relativePath as NSString).standardizingPath
        return visibleRootFolders.compactMap { root in
            let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(standardizedRel) as NSString).standardizingPath
            return fileHierarchyIndex.foldersByFullPath[abs]
        }
    }

    @MainActor
    func exactPathResolutionIssue(
        for userPath: String,
        kind: ExactPathLookupKind,
        rootScope: LookupRootScope = .visibleWorkspace
    ) -> PathResolutionIssue? {
        let trimmedInput = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else {
            return .emptyInput
        }
        if StandardizedPath.containsNUL(trimmedInput) {
            return .invalidPathCharacters(
                input: trimmedInput,
                reason: "embedded NUL (\\0) characters are not allowed"
            )
        }
        if isExplicitSystemPath(trimmedInput) {
            return nil
        }

        let standardized = (normalizeUserInputPath(trimmedInput) as NSString).standardizingPath
        guard !standardized.hasPrefix("/") else {
            return nil
        }

        let roots = visibleWorkspaceRoots()
        guard !roots.isEmpty else {
            return nil
        }

        switch WorkspaceAliasResolver.resolve(
            userPath: standardized,
            roots: roots,
            options: RootAliasOptions(
                requireRemainder: false,
                allowCompatibilityAlias: true,
                disambiguateRealSubpath: false
            )
        ) {
        case let .ambiguous(alias, matchingRoots):
            return .ambiguousAlias(alias: alias, matchingRoots: matchingRoots)
        case let .bareRoot(root, _):
            switch kind {
            case .folder, .either:
                if visibleRootFolders.contains(where: { $0.id == root.id }) {
                    return nil
                }
            case .file:
                break
            }
        case let .prefixed(root, _, remainder):
            let standardizedRemainder = StandardizedPath.relative(remainder)
            let abs = StandardizedPath.absolute(StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: standardizedRemainder
            ))
            switch kind {
            case .file:
                if findFileByFullPath(abs) != nil { return nil }
            case .folder:
                if findFolderByFullPath(abs) != nil { return nil }
            case .either:
                if findFileByFullPath(abs) != nil || findFolderByFullPath(abs) != nil { return nil }
            }
        case .notAliasPrefixed:
            break
        }

        let relative = StandardizedPath.relative(standardized.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        guard !relative.isEmpty else {
            return nil
        }

        let matchingRoots = roots.filter { root in
            let abs = StandardizedPath.absolute(StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: relative
            ))
            switch kind {
            case .file:
                return findFileByFullPath(abs) != nil
            case .folder:
                return findFolderByFullPath(abs) != nil
            case .either:
                return findFileByFullPath(abs) != nil || findFolderByFullPath(abs) != nil
            }
        }

        guard matchingRoots.count > 1 else {
            return nil
        }
        return .ambiguousRootMatch(input: trimmedInput, candidateRoots: matchingRoots)
    }

    func resolveVisibleRootAlias(
        _ userPath: String,
        requireRemainder: Bool,
        disambiguateRealSubpath: Bool
    ) -> RootAliasResolution {
        WorkspaceAliasResolver.resolve(
            userPath: normalizeUserInputPath(userPath),
            roots: visibleWorkspaceRoots(),
            options: RootAliasOptions(
                requireRemainder: requireRemainder,
                allowCompatibilityAlias: true,
                disambiguateRealSubpath: requireRemainder && disambiguateRealSubpath
            ),
            rootHasRealSubpath: { root, alias in
                guard let rootVM = self.visibleRootFolders.first(where: { $0.id == root.id }) else { return false }
                return self.rootHasRealSubfolder(named: alias, under: rootVM)
            }
        )
    }

    func checkVisibleRootAliasPrefix(
        _ userPath: String,
        requireRemainder: Bool
    ) -> RootAliasPrefixCheck {
        switch resolveVisibleRootAlias(userPath, requireRemainder: requireRemainder, disambiguateRealSubpath: false) {
        case .notAliasPrefixed:
            .notPrefixed
        case .bareRoot where requireRemainder:
            .notPrefixed
        case let .bareRoot(root, alias):
            .uniqueRoot(root: visibleRootSnapshot(root), alias: alias)
        case let .prefixed(root, alias, _):
            .uniqueRoot(root: visibleRootSnapshot(root), alias: alias)
        case let .ambiguous(alias, matchingRoots):
            .ambiguous(alias: alias, matchingRoots: matchingRoots.map(\.renderedLabel))
        }
    }

    func resolveVisibleAliasPrefixedAbsolutePathResolution(
        _ userPath: String,
        requireRemainder: Bool
    ) -> VisibleAliasResolution {
        switch resolveVisibleRootAlias(userPath, requireRemainder: requireRemainder, disambiguateRealSubpath: false) {
        case .notAliasPrefixed, .bareRoot:
            return .notAliasPrefixed
        case let .prefixed(root, _, remainder):
            let standardizedRemainder = StandardizedPath.relative(remainder)
            let abs = StandardizedPath.absolute(StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: standardizedRemainder
            ))
            return .resolved(abs)
        case let .ambiguous(alias, matchingRoots):
            return .ambiguous(alias: alias, matchingRoots: matchingRoots.map(\.renderedLabel))
        }
    }

    func resolveVisibleAliasPrefixedAbsolutePathIfPossible(
        _ userPath: String,
        requireRemainder: Bool
    ) throws -> String? {
        switch resolveVisibleAliasPrefixedAbsolutePathResolution(userPath, requireRemainder: requireRemainder) {
        case .notAliasPrefixed:
            return nil
        case let .resolved(abs):
            return abs
        case let .ambiguous(alias, matchingRoots):
            let matchingRootsRefs = matchingRoots.compactMap { label in
                visibleWorkspaceRoots().first(where: { $0.renderedLabel == label })
            }
            throw RootAliasResolutionError.issue(.ambiguousAlias(alias: alias, matchingRoots: matchingRootsRefs))
        }
    }

    private func findDeepestMatchingSubfolder(_ fullOrRelativePath: String) -> FolderViewModel? {
        let standardizedPath = (fullOrRelativePath as NSString).standardizingPath
        let pathComponents = standardizedPath
            .split(separator: "/")
            .map(String.init)

        var currentFolder: FolderViewModel? = nil
        for root in rootFolders {
            if standardizedPath.hasPrefix(root.standardizedFullPath) || root.name == pathComponents.first {
                currentFolder = root
                break
            }
        }

        for component in pathComponents {
            guard let folderSoFar = currentFolder else { break }
            if let childFolder = folderSoFar.children
                .compactMap({ item -> FolderViewModel? in
                    if case let .folder(f) = item { return f }
                    return nil
                })
                .first(where: { $0.name == component })
            {
                currentFolder = childFolder
            } else {
                break
            }
        }

        return currentFolder
    }

    func applyPresetFileSelections(_ filePaths: [String]) async {
        await clearSelection()

        // Use bulk lookup for efficiency
        let fileVMs = await findFiles(atPaths: filePaths)

        // Batch-toggle files in original order with a single flush
        await MainActor.run {
            self.performSelectionBatch {
                for path in filePaths {
                    if let fileVM = fileVMs[path], !fileVM.isChecked {
                        fileVM.setIsChecked(true)
                    }
                }
            }
        }
    }

    func applyWorkspaceState(_ workspace: WorkspaceModel) async {
        // Clear previous expansion state
        for rootFolder in rootFolders {
            rootFolder.collapseRecursively()
        }

        let activeTab = workspace.composeTabs.first { $0.id == workspace.activeComposeTabID } ?? workspace.composeTabs.first
        let expandedFolders = activeTab?.expandedFolders ?? []
        let selectedPaths = activeTab?.selection.selectedPaths ?? []

        // Apply new expansion state
        for folderPath in expandedFolders {
            if let folderVM = findFolderByFullPath(folderPath) {
                folderVM.setExpanded(true)
            }
        }

        await clearSelection()

        // Use bulk lookup for efficiency
        let fileVMs = await findFiles(atPaths: selectedPaths)

        // Batch toggle all target files once
        await MainActor.run {
            self.performSelectionBatch {
                for filePath in selectedPaths {
                    if let fileVM = fileVMs[filePath], !fileVM.isChecked {
                        fileVM.setIsChecked(true)
                    }
                }
            }
        }
        refreshRootFolderState()
    }

    func noteFoldersLoaded(paths: [String]) {
        for p in paths {
            rootShellLoadedPaths.insert((p as NSString).standardizingPath)
        }
    }

    func isRootFolderLoaded(_ path: String) -> Bool {
        let stdPath = (path as NSString).standardizingPath
        return rootShellLoadedPaths.contains(stdPath)
    }

    @MainActor
    func refreshSlicesFromDisk(forRootURL rootURL: URL) async {
        guard let scope = try? currentPartitionScope() else { return }
        let rootPath = StandardizedPath.absolute(rootURL.path)
        let data = await selectionSliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
        if data.isEmpty {
            if currentSlicesByRoot.removeValue(forKey: rootPath) != nil {
                requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
            }
            return
        }
        currentSlicesByRoot[rootPath] = data
        requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
    }

    @MainActor
    func migrateSlicesForRename(rootPath: String, from oldRelativePath: String, to newRelativePath: String) async {
        guard let scope = try? currentPartitionScope() else { return }

        let normalizedRoot = StandardizedPath.absolute(rootPath)
        let normalizedOld = StandardizedPath.relative(oldRelativePath)
        let normalizedNew = StandardizedPath.relative(newRelativePath)
        guard normalizedOld != normalizedNew else { return }

        guard currentSlicesByRoot[normalizedRoot]?[normalizedOld] != nil else { return }

        do {
            let postAddition = try await selectionSliceCoordinator.moveSliceState(
                rootPath: normalizedRoot,
                oldRelativePath: normalizedOld,
                newRelativePath: normalizedNew,
                scope: scope
            )
            if postAddition.isEmpty {
                currentSlicesByRoot.removeValue(forKey: normalizedRoot)
            } else {
                currentSlicesByRoot[normalizedRoot] = postAddition
            }
            requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
        } catch {
            if Self.isLoggingEnabled {
                print("Failed to migrate selection slices from \(normalizedOld) to \(normalizedNew): \(error)")
            }
        }
    }

    // MARK: - Δ‑set coalescing  (file & folder events)

    private func coalesceDeltas(_ deltas: [FileSystemDelta], inRoot standardizedRoot: String? = nil) -> [FileSystemDelta] {
        FileSystemDeltaPreparation.coalesce(deltas, inRoot: standardizedRoot)
    }

    #if DEBUG
        struct RootReferenceCleanupMetrics: Equatable {
            let totalFolderKeys: Int
            let matchedFolderKeys: Int
            let cleanupCandidateFolderKeys: Int
            let totalFileKeys: Int
            let matchedFileKeys: Int
            let cleanupCandidateFileKeys: Int
            let usedFallbackGlobalScan: Bool
        }

        struct AppliedIndexProjectionIndexSnapshot: Equatable {
            let filePathsByID: [UUID: String]
            let folderPathsByID: [UUID: String]
            let fileIDsByPath: [String: UUID]
            let folderIDsByPath: [String: UUID]
        }

        @MainActor
        func currentSlicesByRootForTesting() -> [String: [String: PartitionStore.StoredSlices]] {
            currentSlicesByRoot
        }

        @MainActor
        func applyWorkspaceAppliedIndexEventForTesting(_ event: WorkspaceAppliedIndexBatchEvent) async {
            await handleWorkspaceAppliedIndexEvent(event)
        }

        @MainActor
        func appliedIndexProjectedFileForTesting(id: UUID) -> FileViewModel? {
            fileHierarchyIndex.filesByID[id]
        }

        func appliedIndexProjectionIndexSnapshotForTesting() -> AppliedIndexProjectionIndexSnapshot {
            AppliedIndexProjectionIndexSnapshot(
                filePathsByID: fileHierarchyIndex.filesByID.mapValues(\.standardizedFullPath),
                folderPathsByID: fileHierarchyIndex.foldersByID.mapValues(\.standardizedFullPath),
                fileIDsByPath: fileHierarchyIndex.filesByFullPath.mapValues(\.id),
                folderIDsByPath: fileHierarchyIndex.foldersByFullPath.mapValues(\.id)
            )
        }

        @MainActor
        func coalesceDeltasForTesting(_ deltas: [FileSystemDelta], inRoot standardizedRoot: String? = nil) -> [FileSystemDelta] {
            coalesceDeltas(deltas, inRoot: standardizedRoot)
        }

        @MainActor
        func rootReferenceCleanupMetricsForTesting(_ folder: FolderViewModel) -> RootReferenceCleanupMetrics {
            let rootPrefix = folder.standardizedFullPath
            let folderKeys = Array(fileHierarchyIndex.foldersByFullPath.keys)
            let fileKeys = Array(fileHierarchyIndex.filesByFullPath.keys)
            let cleanup = rootReferenceCleanupPlan(for: folder)
            return RootReferenceCleanupMetrics(
                totalFolderKeys: folderKeys.count,
                matchedFolderKeys: folderKeys.count(where: { StandardizedPath.isDescendant($0, of: rootPrefix) }),
                cleanupCandidateFolderKeys: cleanup.folderPaths.count,
                totalFileKeys: fileKeys.count,
                matchedFileKeys: fileKeys.count(where: { StandardizedPath.isDescendant($0, of: rootPrefix) }),
                cleanupCandidateFileKeys: cleanup.filePaths.count,
                usedFallbackGlobalScan: cleanup.usedFallbackGlobalScan
            )
        }

        @MainActor
        func latestIndexRebuildPerfSampleForTesting() -> IndexRebuildPerfSample? {
            lastIndexRebuildPerfSample
        }

        @MainActor
        func latestDeltaReplayPerfSampleForTesting() -> DeltaReplayPerfSample? {
            lastDeltaReplayPerfSample
        }

        @MainActor
        func latestImmediateReplayPerfSampleForTesting() -> ImmediateReplayPerfSample? {
            lastImmediateReplayPerfSample
        }

        func resetReplayPerfSamplesForTesting() {
            lastIndexRebuildPerfSample = nil
            lastDeltaReplayPerfSample = nil
            lastImmediateReplayPerfSample = nil
            currentRootReplayPerfSample = nil
        }

        @MainActor
        func seedSelectionSlicesForTesting(_ ranges: [LineRange], for file: FileViewModel) {
            setSelectionSlices(ranges, forFileID: file.id)
        }

        @MainActor
        func setDeltaReplayTuningForTesting(
            chunkSize: Int?,
            interChunkDelayNanoseconds: UInt64?
        ) {
            deltaReplayChunkSizeOverride = chunkSize
            deltaReplayInterChunkDelayNanosecondsOverride = interChunkDelayNanoseconds
            let store = workspaceFileContextStore
            Task { [store] in
                await store.updateDeferredReplayImmediateChunkSizeOverride(chunkSize)
            }
        }

        @MainActor
        func registerRootFolderForTesting(_ folder: FolderViewModel, service: FileSystemService? = nil) {
            if !rootFolders.contains(where: { $0.id == folder.id }) {
                addRootFolder(folder)
            }
            if service != nil {
                // RFM intentionally no longer owns FileSystemService/watch subscriptions, even for tests.
                // Tests that need replay ingress should feed deltas through receiveWatcherFileSystemDeltasForTesting.
                let rootKey = folder.standardizedFullPath
                let replayIngressGeneration = advanceRootReplayIngressGeneration(forRootKey: rootKey)
                let store = workspaceFileContextStore
                Task { [store] in
                    await store.registerDeferredReplayRootGeneration(replayIngressGeneration, forRootKey: rootKey)
                }
            }
            rebuildFileHierarchyIndex(for: folder)
        }

        @MainActor
        @discardableResult
        func ensureReplayIngressRegistrationForTesting(forRootFolder folder: FolderViewModel) async -> UInt64 {
            let rootKey = folder.standardizedFullPath
            let generation = currentRootReplayIngressGeneration(forRootKey: rootKey)
                ?? advanceRootReplayIngressGeneration(forRootKey: rootKey)
            await workspaceFileContextStore.registerDeferredReplayRootGeneration(generation, forRootKey: rootKey)
            return generation
        }

        @MainActor
        func receiveWatcherFileSystemDeltasForTesting(
            _ deltas: [FileSystemDelta],
            forRootFolder folder: FolderViewModel,
            capturedGeneration: UInt64
        ) async {
            let ingress = await workspaceFileContextStore.ingestDeferredReplayLiveDeltas(
                deltas,
                forRootKey: folder.standardizedFullPath,
                rootGeneration: capturedGeneration
            )
            await handleDeferredReplayIngressResult(ingress)
        }

        @MainActor
        func injectIndexedFileForTesting(_ file: FileViewModel) {
            fileHierarchyIndex.insertFile(file, rootKey: file.standardizedRootFolderPath)
        }

        @MainActor
        func injectIndexedFolderForTesting(_ folder: FolderViewModel) {
            fileHierarchyIndex.insertFolder(folder, rootKey: StandardizedPath.absolute(folder.rootPath))
        }

        /// Attach the selection callback and toggle a file into `selectedFiles`
        /// through the normal commit path. Mirrors what `attachSelectionCallback`
        /// does for fresh view models so tests can exercise code paths that read
        /// `selectedFiles` (e.g. Agent Mode file-tag suggestions).
        @MainActor
        func selectFileForTesting(_ file: FileViewModel) {
            file.onCheckStateChanged = { [weak self] changed, isChecked in
                self?.handleCheckStateChanged(changed, isChecked: isChecked)
            }
            setFileToggled(file, isToggled: true)
        }

        @MainActor
        func enqueuePendingDeltasForTesting(_ deltas: [FileSystemDelta], forRootFolder folder: FolderViewModel) async {
            _ = await workspaceFileContextStore.enqueueDeferredReplayDeltas(deltas, forRootKey: folder.standardizedFullPath)
        }

        @MainActor
        func applyFileSystemDeltasForTesting(
            _ deltas: [FileSystemDelta],
            forRootFolder folder: FolderViewModel
        ) async {
            await applyFileSystemDeltas(
                deltas,
                forRootKey: folder.standardizedFullPath,
                deferIfUnfocused: false
            )
        }

        @MainActor
        func receiveLiveFileSystemDeltasForTesting(
            _ deltas: [FileSystemDelta],
            forRootFolder folder: FolderViewModel
        ) async {
            await applyFileSystemDeltas(
                deltas,
                forRootKey: folder.standardizedFullPath,
                deferIfUnfocused: true
            )
        }

        @MainActor
        func pendingDeltaCountForTesting(forRootFolder folder: FolderViewModel) async -> Int {
            await workspaceFileContextStore.pendingDeferredReplayDeltaCount(forRootKey: folder.standardizedFullPath)
        }

        #if DEBUG
            @MainActor
            func deferredReplayBufferDiagnosticsForTesting() async -> DeferredReplayBufferDiagnostics {
                await workspaceFileContextStore.deferredReplayDiagnosticsSnapshot()
            }
        #endif

        @MainActor
        func waitForDeltaReplayCompletionForTesting() async {
            while true {
                if let task = deltaReplayTask {
                    await task.value
                    continue
                }
                if await !(workspaceFileContextStore.hasDeferredReplayPendingWork()), !isReplayingDeltas {
                    return
                }
                await Task.yield()
            }
        }
    #endif
}
