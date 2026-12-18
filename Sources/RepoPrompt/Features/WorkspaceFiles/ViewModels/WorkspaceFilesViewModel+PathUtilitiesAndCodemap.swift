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

// MARK: - Path utilities (new helper)

extension WorkspaceFilesViewModel {
    struct SearchScopeParseResult {
        let spec: SearchPathFilterSpec
        let issues: [PathResolutionIssue]
    }

    /// Lexical load identity for configured workspace roots; not filesystem or symlink identity.
    func workspaceRootIdentity(for input: String) -> String? {
        StandardizedPath.canonicalWorkspaceRootPath(input)
    }

    func canonicalURL(for path: String, assumingDirectory: Bool = false) -> URL {
        let normalized = normalizeUserInputPath(path)
        return URL(fileURLWithPath: normalized, isDirectory: assumingDirectory)
    }

    func canonicalURL(for url: URL, assumingDirectory: Bool = false) -> URL {
        canonicalURL(for: url.path, assumingDirectory: assumingDirectory)
    }

    @MainActor
    private func searchFolderSuffixIndex(
        for scope: LookupRootScope
    ) async -> SearchFolderSuffixIndex<SearchFolderPathSnapshot> {
        let generation = currentHierarchyGenerationSignature()
        if let cached = cachedSearchFolderSuffixIndexByScope[scope], cached.generation == generation {
            return cached.index
        }
        let allowedRootPaths: Set<String>? = scope == .allLoaded
            ? nil
            : Set(roots(in: scope).map(\.standardizedFullPath))
        var snapshotsByFullPath: [String: SearchFolderPathSnapshot] = [:]
        snapshotsByFullPath.reserveCapacity(fileHierarchyIndex.foldersByFullPath.count)
        for (fullPath, folder) in fileHierarchyIndex.foldersByFullPath {
            if let allowedRootPaths, !allowedRootPaths.contains(StandardizedPath.absolute(folder.rootPath)) {
                continue
            }
            snapshotsByFullPath[fullPath] = SearchFolderPathSnapshot(
                fullPath: folder.standardizedFullPath,
                relativePath: folder.relativePath
            )
        }
        let index = await SearchFolderSuffixIndexOffMain.build(
            foldersByFullPath: snapshotsByFullPath,
            caseInsensitive: true
        )
        if currentHierarchyGenerationSignature() == generation {
            cachedSearchFolderSuffixIndexByScope[scope] = (generation, index)
        }
        return index
    }

    private static let protectedLiteralTopLevelAbsoluteComponents: Set<String> = [
        "applications", "bin", "cores", "dev", "etc", "home", "library", "opt",
        "private", "sbin", "system", "tmp", "users", "usr", "var", "volumes"
    ]

    @MainActor
    func resolveLeadingSlashRootAlias(
        from standardizedPath: String,
        requireRemainder: Bool
    ) -> RootAliasResolution? {
        guard standardizedPath.hasPrefix("/") else { return nil }
        let candidate = String(standardizedPath.dropFirst())
        guard !candidate.isEmpty else { return nil }
        let resolution = resolveVisibleRootAlias(
            candidate,
            requireRemainder: requireRemainder,
            disambiguateRealSubpath: false
        )
        switch resolution {
        case .bareRoot, .prefixed, .ambiguous:
            return resolution
        case .notAliasPrefixed:
            if let firstComponent = candidate.split(separator: "/").first,
               !firstComponent.isEmpty,
               Self.protectedLiteralTopLevelAbsoluteComponents.contains(firstComponent.lowercased())
            {
                return nil
            }
            return nil
        }
    }

    @MainActor
    func unmatchedAbsolutePathIssue(
        for standardizedAbsolutePath: String,
        rawInput: String
    ) -> PathResolutionIssue {
        let roots = visibleWorkspaceRoots()

        let isInsideLoadedRoot = roots.contains { root in
            let rootPath = root.standardizedFullPath
            return standardizedAbsolutePath == rootPath
                || standardizedAbsolutePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
        }

        if isInsideLoadedRoot {
            return .unresolved(input: rawInput)
        }

        if let aliasResolution = resolveLeadingSlashRootAlias(from: standardizedAbsolutePath, requireRemainder: false) {
            switch aliasResolution {
            case let .ambiguous(alias, matchingRoots):
                return .ambiguousAlias(alias: alias, matchingRoots: matchingRoots)
            case .bareRoot, .prefixed:
                return .unresolved(input: rawInput)
            case .notAliasPrefixed:
                break
            }
        }

        return .pathOutsideWorkspace(input: rawInput, visibleRoots: roots)
    }

    @MainActor
    private func parseSearchScopePaths(
        _ rawPaths: [String],
        caseInsensitive: Bool,
        rootScope: LookupRootScope = .allLoaded
    ) async -> SearchScopeParseResult {
        let normalizedEntries = rawPaths.compactMap { raw -> (raw: String, normalized: String, hadTrailingSlash: Bool)? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (raw, normalizeUserInputPath(trimmed), trimmed.hasSuffix("/"))
        }
        guard !normalizedEntries.isEmpty else {
            return SearchScopeParseResult(spec: SearchPathFilterSpec(caseInsensitive: caseInsensitive, clauses: []), issues: [])
        }

        var clauses: [SearchPathClause] = []
        var issues: [PathResolutionIssue] = []
        var seenClauses = Set<String>()
        var cachedSuffixIndex: SearchFolderSuffixIndex<SearchFolderPathSnapshot>?

        func appendClause(_ clause: SearchPathClause) {
            let key = String(describing: clause)
            if seenClauses.insert(key).inserted {
                clauses.append(clause)
            }
        }

        for entry in normalizedEntries {
            let normalized = entry.normalized
            let isWildcard = normalized.contains("*") || normalized.contains("?") || normalized.contains("[")
            if isWildcard {
                let aliasResolution = resolveLeadingSlashRootAlias(from: normalized, requireRemainder: true)
                switch aliasResolution ?? resolveVisibleRootAlias(normalized, requireRemainder: true, disambiguateRealSubpath: false) {
                case let .prefixed(root, _, remainder):
                    appendClause(.glob(pattern: remainder, restrictedRootPath: root.standardizedFullPath))
                case let .ambiguous(alias, matchingRoots):
                    issues.append(.ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
                case .notAliasPrefixed, .bareRoot:
                    appendClause(.glob(pattern: normalized, restrictedRootPath: nil))
                }
                continue
            }

            let standardized = (normalized as NSString).standardizingPath
            if !standardized.hasPrefix("/") {
                if let issue = exactPathResolutionIssue(for: entry.raw, kind: .either, rootScope: rootScope) {
                    issues.append(issue)
                    continue
                }
            }
            if standardized.hasPrefix("/") {
                if let file = findFileByFullPath(standardized) {
                    appendClause(.exactFile(absPath: file.standardizedFullPath, relPath: file.standardizedRelativePath, restrictedRootPath: file.standardizedRootFolderPath))
                    continue
                }
                if let folder = findFolderByFullPath(standardized) {
                    appendClause(.exactFolder(
                        absLower: folder.standardizedFullPath.lowercased(),
                        relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                        restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                    ))
                    continue
                }
                if let aliasResolution = resolveLeadingSlashRootAlias(from: standardized, requireRemainder: false) {
                    switch aliasResolution {
                    case let .bareRoot(root, _):
                        if let folder = rootFolders.first(where: { $0.id == root.id }) {
                            appendClause(.exactFolder(
                                absLower: folder.standardizedFullPath.lowercased(),
                                relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                                restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                            ))
                            continue
                        }
                    case let .prefixed(root, _, remainder):
                        let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
                        if let file = findFileByFullPath(abs) {
                            appendClause(.exactFile(absPath: file.standardizedFullPath, relPath: file.standardizedRelativePath, restrictedRootPath: file.standardizedRootFolderPath))
                            continue
                        }
                        if let folder = findFolderByFullPath(abs) {
                            appendClause(.exactFolder(
                                absLower: folder.standardizedFullPath.lowercased(),
                                relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                                restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                            ))
                            continue
                        }
                    case let .ambiguous(alias, matchingRoots):
                        issues.append(.ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
                        continue
                    case .notAliasPrefixed:
                        break
                    }
                }
                issues.append(unmatchedAbsolutePathIssue(for: standardized, rawInput: entry.raw))
                continue
            }

            if !entry.hadTrailingSlash {
                if let file = findFileByRelativePath(standardized, scope: rootScope) {
                    appendClause(.exactFile(absPath: file.standardizedFullPath, relPath: file.standardizedRelativePath, restrictedRootPath: file.standardizedRootFolderPath))
                    continue
                }
                switch resolveVisibleRootAlias(standardized, requireRemainder: true, disambiguateRealSubpath: false) {
                case let .prefixed(root, _, remainder):
                    let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
                    if let file = findFileByFullPath(abs) {
                        appendClause(.exactFile(absPath: file.standardizedFullPath, relPath: file.standardizedRelativePath, restrictedRootPath: file.standardizedRootFolderPath))
                        continue
                    }
                    if let folder = findFolderByFullPath(abs) {
                        appendClause(.exactFolder(
                            absLower: folder.standardizedFullPath.lowercased(),
                            relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                            restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                        ))
                        continue
                    }
                case let .ambiguous(alias, matchingRoots):
                    issues.append(.ambiguousAlias(alias: alias, matchingRoots: matchingRoots))
                    continue
                case .notAliasPrefixed, .bareRoot:
                    break
                }
            }

            if let folder = resolveFolderInput(entry.raw, rootScope: rootScope).folder {
                appendClause(.exactFolder(
                    absLower: folder.standardizedFullPath.lowercased(),
                    relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                    restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                ))
                continue
            }

            if !standardized.hasPrefix("/") {
                let suffixIndex: SearchFolderSuffixIndex<SearchFolderPathSnapshot> = if let existing = cachedSuffixIndex {
                    existing
                } else {
                    await searchFolderSuffixIndex(for: rootScope)
                }
                cachedSuffixIndex = suffixIndex
                let suffixMatches = resolveFoldersBySuffixFragment(standardized, using: suffixIndex, caseInsensitive: true)
                if !suffixMatches.isEmpty {
                    var matchedAny = false
                    for match in suffixMatches {
                        guard let folder = findFolderByFullPath(match.fullPath) else { continue }
                        matchedAny = true
                        appendClause(.exactFolder(
                            absLower: folder.standardizedFullPath.lowercased(),
                            relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                            restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                        ))
                    }
                    if matchedAny { continue }
                }
            }

            if !entry.hadTrailingSlash {
                if let lookup = await workspaceFileContextStore.lookupPath(
                    WorkspacePathLookupRequest(userPath: standardized, profile: .mcpSearchScope, rootScope: rootScope)
                ) {
                    let abs = lookup.location.absolutePath
                    if let folder = findFolderByFullPath(abs) {
                        appendClause(.exactFolder(
                            absLower: folder.standardizedFullPath.lowercased(),
                            relLower: (folder.relativePath as NSString).standardizingPath.lowercased(),
                            restrictedRootPath: (folder.rootPath as NSString).standardizingPath
                        ))
                        continue
                    }
                    if let file = findFileByFullPath(abs) {
                        appendClause(.exactFile(absPath: file.standardizedFullPath, relPath: file.standardizedRelativePath, restrictedRootPath: file.standardizedRootFolderPath))
                        continue
                    }
                }
            }

            appendClause(.legacyPrefix(candidateLower: standardized.lowercased()))
        }

        return SearchScopeParseResult(
            spec: SearchPathFilterSpec(caseInsensitive: caseInsensitive, clauses: clauses),
            issues: issues
        )
    }

    func normalizeFilterPaths(_ paths: [String]) async -> [String] {
        let selectedPaths = Set(selectedFiles.map(\.fullPath))
        var normalized: [String] = []
        normalized.reserveCapacity(paths.count)

        for path in paths {
            let rawTrimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            let hadTrailingSlash = rawTrimmed.hasSuffix("/")

            let standardized = normalizeUserInputPath(path)
            if standardized.hasPrefix("/") {
                normalized.append(standardized)
                continue
            }

            if let issue = exactPathResolutionIssue(for: standardized, kind: .either) {
                switch issue {
                case .ambiguousAlias, .ambiguousRootMatch:
                    normalized.append((standardized as NSString).standardizingPath)
                    continue
                default:
                    break
                }
            }

            // Check for bare root alias (e.g., "RepoPrompt" or "RepoPrompt/")
            if let rootAbs = resolveBareVisibleRootAliasAbsolutePath(standardized) {
                normalized.append(rootAbs)
                continue
            }

            // Check for alias-prefixed path with remainder (e.g., "RepoPrompt/src")
            switch resolveVisibleAliasPrefixedAbsolutePathResolution(standardized, requireRemainder: true) {
            case let .resolved(abs):
                normalized.append(abs)
                continue
            default:
                break
            }

            // Respect explicit directory intent and avoid file-path fuzzy resolution.
            if hadTrailingSlash {
                normalized.append(standardized)
                continue
            }

            if let lookup = await workspaceFileContextStore.lookupPath(
                WorkspacePathLookupRequest(
                    userPath: standardized,
                    profile: .uiAssisted,
                    selectedFileFullPaths: selectedPaths
                )
            ) {
                normalized.append(lookup.location.absolutePath)
            } else {
                normalized.append(standardized)
            }
        }

        return normalized
    }

    /// Resolves a bare root alias (just the root name, no subpath) to its absolute path.
    /// Returns `nil` if the input is not a bare root alias or is ambiguous.
    ///
    /// Examples:
    /// - "RepoPrompt/" → "/Users/.../RepoPrompt" (trailing slash is stripped)
    /// - "RepoPrompt/src" → nil (has remainder, use resolveVisibleAliasPrefixedAbsolutePathResolution instead)
    /// - "/absolute/path" → nil (absolute paths are not aliases)
    @MainActor
    private func resolveBareVisibleRootAliasAbsolutePath(_ userPath: String) -> String? {
        let standardized = normalizeUserInputPath(userPath)

        // Absolute paths are not aliases
        guard !standardized.hasPrefix("/") else { return nil }

        // Trim leading/trailing slashes to get the bare alias
        let trimmed = standardized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }

        // Must be a single component (no "/" inside) to be a bare root alias
        guard !trimmed.contains("/") else { return nil }

        // Use existing alias classification
        switch checkVisibleRootAliasPrefix(trimmed, requireRemainder: false) {
        case let .uniqueRoot(root, _):
            return root.standardizedFullPath
        default:
            return nil
        }
    }
}

@inline(__always)
private func isUnder(_ path: String, root: String) -> Bool {
    path.isDescendant(of: root)
}

func relativePath(from userPath: String, rootPath: String) throws -> String {
    let standard = (userPath as NSString).standardizingPath
    if standard.hasPrefix("/") {
        // absolute – must lie under the same root
        guard standard.hasPrefix(rootPath) else {
            throw FileSystemError.invalidRelativePath
        }
        return String(
            standard.dropFirst(rootPath.count)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        )
    }
    return standard
}

extension String {
    /// `true` if the receiver is *equal* to `parent` **or** lies *inside* it.
    /// Standardizes once at the boundary, then uses cheap string prefix checks.
    func isDescendant(of parent: String) -> Bool {
        StandardizedPath.isDescendant(
            StandardizedPath.absolute(self),
            of: StandardizedPath.absolute(parent)
        )
    }
}

// MARK: - Batch selection helpers

extension WorkspaceFilesViewModel {
    /// Atomically commit selection state changes to both selectedFiles and selectedFileIDs.
    /// Ensures both collections stay in sync with one assignment point.
    @MainActor
    func commitSelectionState(_ newFiles: [FileViewModel], _ newIDs: Set<UUID>) {
        // Fast-exit if nothing changes (preserves @Published churn)
        let idsUnchanged = (newIDs == selectedFileIDs)
        let filesUnchanged: Bool = {
            if newFiles.count != selectedFiles.count { return false }
            // Compare by stable identity (UUID)
            let lhs = newFiles.map(\.id)
            let rhs = selectedFiles.map(\.id)
            return lhs == rhs
        }()
        if idsUnchanged, filesUnchanged {
            return
        }

        #if DEBUG
            assert(Set(newFiles.map(\.id)) == newIDs, "Selection state mismatch: files vs. IDs")
        #endif

        selectedFileIDs = newIDs
        setSelectedFiles(newFiles)
        requestSelectionSliceSnapshotRebuild(reason: "commitSelectionState")

        // Only clear auto-codemap files automatically when auto mode is ON.
        // In manual mode, keep codemap files even if selection becomes empty.
        if newFiles.isEmpty {
            if codemapAutoEnabled {
                invalidateAutomaticCodemapSelection()
                resetAutoCodemapFiles([])
            }
            // Do not flip codemapAutoEnabled here; explicit flows (clearSelection, tools) decide that.
        }

        // Only run auto-codemap sync when in auto mode and there are selected files to infer from.
        if codemapAutoEnabled, !selectedFiles.isEmpty {
            scheduleAutoCodemapSync()
        }
    }

    /// Clear both selected files and IDs in one atomic operation.
    @MainActor
    func resetSelection() {
        commitSelectionState([], [])
    }

    /// Remove a single file from selection state if present. Returns true if a change occurred.
    @MainActor
    @discardableResult
    private func removeSelectedFileIfPresent(_ file: FileViewModel) -> Bool {
        var newIDs = selectedFileIDs
        let removed = (newIDs.remove(file.id) != nil)
        if removed {
            var newFiles = selectedFiles
            newFiles.removeAll { $0.id == file.id }
            commitSelectionState(newFiles, newIDs)
        }
        return removed
    }

    /// Remove a set of selected IDs along with their corresponding files. Returns true if any change occurred.
    @MainActor
    @discardableResult
    func removeSelectedIDs(_ idsToRemove: Set<UUID>) -> Bool {
        guard !idsToRemove.isEmpty else { return false }
        let intersection = selectedFileIDs.intersection(idsToRemove)
        guard !intersection.isEmpty else { return false }
        let newIDs = selectedFileIDs.subtracting(idsToRemove)
        let newFiles = selectedFiles.filter { !idsToRemove.contains($0.id) }
        commitSelectionState(newFiles, newIDs)
        return true
    }

    /// Rebuild the ID set from the current selectedFiles array to guarantee consistency.
    @MainActor
    func normalizeSelectionState() {
        let recomputed = Set(selectedFiles.map(\.id))
        commitSelectionState(selectedFiles, recomputed)
    }

    /// Centralised callback used by every FileViewModel.
    @MainActor
    func handleCheckStateChanged(
        _ file: FileViewModel,
        isChecked: Bool
    ) {
        if isSelectionBatching {
            if isChecked {
                pendingSelectionAdds.append(file)
            } else {
                pendingSelectionRemoves.append(file)
            }
            return
        }
        updateSelection(for: file, isChecked: isChecked)
    }

    /// O(1) selection update – never touches UI except the single publisher.
    @MainActor
    private func updateSelection(
        for file: FileViewModel,
        isChecked: Bool
    ) {
        var newIDs = selectedFileIDs
        var newFiles = selectedFiles

        if isChecked {
            if newIDs.insert(file.id).inserted {
                newFiles.append(file)
            }
        } else {
            if newIDs.remove(file.id) != nil {
                newFiles.removeAll { $0.id == file.id }
            }
        }

        commitSelectionState(newFiles, newIDs)
        fileTogglePublisher.send(file)
    }

    /// Execute `work` while coalescing per-file callbacks into a single flush.
    @MainActor
    func performSelectionBatch(_ work: () -> Void) {
        guard !isSelectionBatching else { work()
            return
        }
        isSelectionBatching = true
        work()
        isSelectionBatching = false
        flushPendingSelectionChanges()
    }

    @MainActor
    private func flushPendingSelectionChanges() {
        // Fast-exit ─ nothing queued
        if pendingSelectionAdds.isEmpty, pendingSelectionRemoves.isEmpty { return }

        // Start from the current snapshot
        var newArray = selectedFiles
        var newIDSet = selectedFileIDs

        // ➊ Removals ---------------------------------------------------------
        if !pendingSelectionRemoves.isEmpty {
            let removeIDs = Set(pendingSelectionRemoves.map(\.id))
            newArray.removeAll { removeIDs.contains($0.id) }
            newIDSet.subtract(removeIDs)

            // Notify listeners once per removed file (keeps UI in sync)
            for file in pendingSelectionRemoves {
                fileTogglePublisher.send(file)
            }
            pendingSelectionRemoves.removeAll()
        }

        // ➋ Additions --------------------------------------------------------
        if !pendingSelectionAdds.isEmpty {
            let toAppend = pendingSelectionAdds.filter { newIDSet.insert($0.id).inserted }
            newArray.append(contentsOf: toAppend)

            for file in toAppend {
                fileTogglePublisher.send(file)
            }
            pendingSelectionAdds.removeAll()
        }

        // ➌ Deduplicate (safety) then commit – single @Published write
        let unique: [FileViewModel]
        if newArray.count == newIDSet.count {
            unique = newArray
        } else {
            var seen = Set<UUID>()
            unique = newArray.filter { seen.insert($0.id).inserted }
        }

        // Atomic commit
        commitSelectionState(unique, newIDSet)
    }

    /// Installs the lightweight callback on a freshly created FileViewModel.
    /// The closure fires on the MainActor already (setIsChecked is @MainActor),
    /// so we call the helper directly—no extra Task hop that would escape the
    /// current selection batch.
    @MainActor
    func attachSelectionCallback(to file: FileViewModel) {
        file.onCheckStateChanged = { [weak self] changed, isChecked in
            self?.handleCheckStateChanged(changed, isChecked: isChecked)
        }
    }

    // MARK: - Auto Codemap Support

    @MainActor
    func resetAutoCodemapFiles(_ files: [FileViewModel]) {
        setAutoCodemapFiles(files)
        autoCodemapFileIDs = Set(files.map(\.id))
    }

    @MainActor
    func resetManualCodemapFiles(_ files: [FileViewModel]) {
        setManualCodemapFiles(files)
        manualCodemapFileIDs = Set(files.map(\.id))
    }

    #if DEBUG
        @MainActor
        func setAutoCodemapFilesForTesting(_ files: [FileViewModel]) {
            resetAutoCodemapFiles(files)
        }

        @MainActor
        func waitForAutoCodemapSyncForTesting() async {
            await autoCodemapSyncTask?.value
        }

        @MainActor
        func handleCodemapMarkerReadinessForTesting(
            _ event: WorkspaceCodemapMarkerReadinessEvent
        ) {
            handleCodemapMarkerReadiness(event)
        }

        @MainActor
        var automaticCodemapReadinessRetryTaskActiveForTesting: Bool {
            autoCodemapReadinessRetryTask != nil
        }

        @MainActor
        var automaticCodemapSelectionGenerationForTesting: UInt64 {
            autoCodemapSelectionGeneration
        }

        @MainActor
        func armAutomaticCodemapReadinessRetryForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            fileID: UUID
        ) {
            invalidateAutomaticCodemapSelection()
            autoCodemapReadinessRetryAvailable = true
            armAutomaticCodemapReadinessRetry(
                pendingMarkers: [AutomaticCodemapPendingMarker(
                    rootEpoch: rootEpoch,
                    fileID: fileID,
                    requestGeneration: 1
                )],
                generation: autoCodemapSelectionGeneration,
                sourceIDs: visibleSelectedFileIDs()
            )
        }

        @MainActor
        func reconstructAutomaticCodemapTargetsForTesting(
            receiptTargets: [WorkspaceCodemapAutomaticSelectionTarget],
            revalidatedTargets: [WorkspaceCodemapAutomaticSelectionTarget],
            sourceIDs: [UUID],
            filesByID: [UUID: FileViewModel]
        ) -> [FileViewModel]? {
            reconstructAutomaticCodemapTargets(
                receiptTargets: receiptTargets,
                revalidatedTargets: revalidatedTargets,
                sourceIDs: sourceIDs,
                filesByID: filesByID
            )
        }

        @MainActor
        func rejectInvalidAutomaticCodemapTargetsForTesting(
            receiptTargets: [WorkspaceCodemapAutomaticSelectionTarget],
            revalidatedTargets: [WorkspaceCodemapAutomaticSelectionTarget],
            sourceIDs: [UUID],
            filesByID: [UUID: FileViewModel]
        ) -> Bool {
            guard reconstructAutomaticCodemapTargets(
                receiptTargets: receiptTargets,
                revalidatedTargets: revalidatedTargets,
                sourceIDs: sourceIDs,
                filesByID: filesByID
            ) != nil else {
                rejectAutomaticCodemapPublicationForRetry()
                return true
            }
            return false
        }

        @MainActor
        var automaticCodemapReadinessRetryPendingForTesting: Bool {
            autoCodemapReadinessRetryPending
        }
    #endif

    @MainActor
    func clearAutoCodemapFiles(disableAuto: Bool = true) {
        if disableAuto {
            enterManualCodemapMode()
        }
        guard !autoCodemapFiles.isEmpty else { return }
        resetAutoCodemapFiles([])
    }

    @MainActor
    func flushAutoCodemapSyncNowIfNeeded() async {
        autoCodemapSyncTask?.cancel()
        autoCodemapSyncTask = nil
        autoCodemapReadinessRetryTask?.cancel()
        autoCodemapReadinessRetryTask = nil
        guard codemapAutoEnabled else { return }

        autoCodemapSelectionGeneration &+= 1
        autoCodemapReadinessRetryAvailable = true
        autoCodemapReadinessRetryPending = false
        autoCodemapPendingMarkers.removeAll()
        let generation = autoCodemapSelectionGeneration
        let sourceIDs = visibleSelectedFileIDs()
        if !autoCodemapFiles.isEmpty {
            resetAutoCodemapFiles([])
        }
        await resolveAutomaticCodemaps(
            generation: generation,
            sourceIDs: sourceIDs,
            requestPolicy: automaticCodemapSelectionRequestPolicy
        )
    }

    @MainActor
    func isAutoCodemapFile(_ file: FileViewModel) -> Bool {
        autoCodemapFileIDs.contains(file.id)
    }

    @MainActor
    func isManualCodemapFile(_ file: FileViewModel) -> Bool {
        manualCodemapFileIDs.contains(file.id)
    }

    @MainActor
    func enterManualCodemapMode() {
        autoCodemapSyncTask?.cancel()
        autoCodemapSyncTask = nil
        codemapAutoEnabled = false
        if !autoCodemapFiles.isEmpty {
            resetAutoCodemapFiles([])
        }
    }

    @MainActor
    func scheduleAutoCodemapSync(readinessTriggered: Bool = false) {
        guard codemapAutoEnabled else { return }
        autoCodemapReadinessRetryTask?.cancel()
        autoCodemapReadinessRetryTask = nil
        if readinessTriggered {
            guard autoCodemapReadinessRetryAvailable,
                  autoCodemapReadinessRetryPending
            else { return }
            autoCodemapReadinessRetryAvailable = false
            autoCodemapReadinessRetryPending = false
            autoCodemapPendingMarkers.removeAll()
        } else {
            autoCodemapReadinessRetryAvailable = true
            autoCodemapReadinessRetryPending = false
            autoCodemapPendingMarkers.removeAll()
        }
        autoCodemapSyncTask?.cancel()
        autoCodemapSelectionGeneration &+= 1
        let generation = autoCodemapSelectionGeneration
        let sourceIDs = visibleSelectedFileIDs()
        if !autoCodemapFiles.isEmpty {
            resetAutoCodemapFiles([])
        }
        let requestPolicy = readinessTriggered
            ? automaticCodemapReadinessRetryPolicy
            : automaticCodemapSelectionRequestPolicy
        autoCodemapSyncTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self else { return }
            defer {
                if self.autoCodemapSelectionGeneration == generation {
                    self.autoCodemapSyncTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            await resolveAutomaticCodemaps(
                generation: generation,
                sourceIDs: sourceIDs,
                requestPolicy: requestPolicy
            )
        }
    }

    @MainActor
    func visibleSelectedFileIDs() -> [UUID] {
        let visibleRootIDs = Set(visibleRootFolders.map(\.id))
        return selectedFiles
            .filter { visibleRootIDs.contains($0.rootIdentifier) }
            .map(\.id)
    }

    @MainActor
    private func automaticCodemapSelectionIsCurrent(
        generation: UInt64,
        sourceIDs: [UUID]
    ) -> Bool {
        !Task.isCancelled &&
            codemapAutoEnabled &&
            autoCodemapSelectionGeneration == generation &&
            visibleSelectedFileIDs() == sourceIDs
    }

    static func automaticCodemapResultNeedsReadinessRetry(
        _ result: WorkspaceCodemapAutomaticSelectionResult
    ) -> Bool {
        result.status == .partial && result.roots.contains { root in
            root.issues.contains { issue in
                if case .targetDemandPending = issue { return true }
                return false
            }
        }
    }

    @MainActor
    private func resolveAutomaticCodemaps(
        generation: UInt64,
        sourceIDs: [UUID],
        requestPolicy: WorkspaceCodemapAutomaticSelectionRequestPolicy
    ) async {
        guard automaticCodemapSelectionIsCurrent(
            generation: generation,
            sourceIDs: sourceIDs
        ) else { return }
        guard !sourceIDs.isEmpty else {
            resetAutoCodemapFiles([])
            return
        }

        let result: WorkspaceCodemapAutomaticSelectionResult
        do {
            result = try await WorkspaceSelectionMutationService(
                store: workspaceFileContextStore,
                automaticSelectionPolicy: requestPolicy,
                automaticSelectionWaiter: automaticCodemapSelectionWaiter
            ).resolveAutomaticCodemapSelection(
                sourceFileIDs: sourceIDs,
                rootScope: .visibleWorkspace
            )
        } catch {
            if automaticCodemapSelectionIsCurrent(
                generation: generation,
                sourceIDs: sourceIDs
            ) {
                resetAutoCodemapFiles([])
            }
            return
        }
        guard automaticCodemapSelectionIsCurrent(
            generation: generation,
            sourceIDs: sourceIDs
        ) else { return }
        switch result.status {
        case .ok, .partial:
            break
        case .pending:
            resetAutoCodemapFiles([])
            if autoCodemapReadinessRetryAvailable {
                await armAutomaticCodemapReadinessRetry(
                    result: result,
                    generation: generation,
                    sourceIDs: sourceIDs
                )
            }
            return
        case .unavailable:
            resetAutoCodemapFiles([])
            return
        }
        guard let receipt = result.receipt else {
            resetAutoCodemapFiles([])
            return
        }
        let receiptTargets = receipt.roots.flatMap(\.targets)
        guard let materializedFilesByID = await materializeAutomaticCodemapTargets(receiptTargets),
              automaticCodemapSelectionIsCurrent(
                  generation: generation,
                  sourceIDs: sourceIDs
              )
        else { return }
        let revalidation = await workspaceFileContextStore.revalidateAutomaticCodemapSelection(
            receipt,
            rootScope: .visibleWorkspace
        )

        guard automaticCodemapSelectionIsCurrent(
            generation: generation,
            sourceIDs: sourceIDs
        ) else { return }
        guard let resolvedTargets = reconstructAutomaticCodemapTargets(
            receiptTargets: receiptTargets,
            revalidatedTargets: revalidation.validTargets,
            sourceIDs: sourceIDs,
            filesByID: materializedFilesByID
        ) else {
            rejectAutomaticCodemapPublicationForRetry()
            return
        }
        autoCodemapReadinessRetryAvailable = true
        autoCodemapReadinessRetryPending = false
        autoCodemapPendingMarkers.removeAll()
        resetAutoCodemapFiles(resolvedTargets)
        if Self.automaticCodemapResultNeedsReadinessRetry(result) {
            await armAutomaticCodemapReadinessRetry(
                result: result,
                generation: generation,
                sourceIDs: sourceIDs
            )
        }
    }

    @MainActor
    private func armAutomaticCodemapReadinessRetry(
        result: WorkspaceCodemapAutomaticSelectionResult,
        generation: UInt64,
        sourceIDs: [UUID]
    ) async {
        let pendingSlots = Set(result.roots.flatMap { root in
            root.issues.compactMap { issue -> WorkspaceCodemapRootScopedFileSlot? in
                guard case let .targetDemandPending(rootEpoch, fileID) = issue else { return nil }
                return WorkspaceCodemapRootScopedFileSlot(rootEpoch: rootEpoch, fileID: fileID)
            }
        })
        let identities = await workspaceFileContextStore.codemapAutomaticSelectionSourceIdentities(
            forFileIDs: pendingSlots.map(\.fileID),
            rootScope: .visibleWorkspace
        )
        guard automaticCodemapSelectionIsCurrent(
            generation: generation,
            sourceIDs: sourceIDs
        ) else { return }
        let pendingMarkers = Set(identities.compactMap { identity -> AutomaticCodemapPendingMarker? in
            let slot = WorkspaceCodemapRootScopedFileSlot(
                rootEpoch: identity.rootEpoch,
                fileID: identity.fileID
            )
            guard pendingSlots.contains(slot) else { return nil }
            return AutomaticCodemapPendingMarker(
                rootEpoch: identity.rootEpoch,
                fileID: identity.fileID,
                requestGeneration: identity.requestGeneration
            )
        })
        armAutomaticCodemapReadinessRetry(
            pendingMarkers: pendingMarkers,
            generation: generation,
            sourceIDs: sourceIDs
        )
    }

    @MainActor
    private func armAutomaticCodemapReadinessRetry(
        pendingMarkers: Set<AutomaticCodemapPendingMarker>,
        generation: UInt64,
        sourceIDs: [UUID]
    ) {
        autoCodemapReadinessRetryPending = true
        autoCodemapPendingMarkers = pendingMarkers
        autoCodemapReadinessRetryTask?.cancel()
        autoCodemapReadinessRetryTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: automaticCodemapReadinessRetryDelay)
            } catch {
                return
            }
            guard automaticCodemapSelectionIsCurrent(
                generation: generation,
                sourceIDs: sourceIDs
            ) else { return }
            autoCodemapReadinessRetryTask = nil
            scheduleAutoCodemapSync(readinessTriggered: true)
        }
    }

    @MainActor
    func invalidateAutomaticCodemapSelection() {
        autoCodemapSyncTask?.cancel()
        autoCodemapSyncTask = nil
        autoCodemapReadinessRetryTask?.cancel()
        autoCodemapReadinessRetryTask = nil
        autoCodemapSelectionGeneration &+= 1
        autoCodemapReadinessRetryAvailable = false
        autoCodemapReadinessRetryPending = false
        autoCodemapPendingMarkers.removeAll()
    }

    @MainActor
    private func materializeAutomaticCodemapTargets(
        _ targets: [WorkspaceCodemapAutomaticSelectionTarget]
    ) async -> [UUID: FileViewModel]? {
        var filesByID = fileHierarchyIndex.filesByID
        for target in targets {
            if let existing = filesByID[target.fileID] {
                guard existing.rootIdentifier == target.rootEpoch.rootID else { return nil }
                continue
            }
            guard let root = visibleRootFolders.first(where: { $0.id == target.rootEpoch.rootID }),
                  let file = await materializeFileForUserInput(
                      URL(fileURLWithPath: root.standardizedFullPath)
                          .appendingPathComponent(target.logicalPath.standardizedRelativePath)
                          .path
                  ),
                  file.id == target.fileID,
                  file.rootIdentifier == target.rootEpoch.rootID
            else { return nil }
            filesByID[file.id] = file
        }
        return filesByID
    }

    @MainActor
    private func reconstructAutomaticCodemapTargets(
        receiptTargets: [WorkspaceCodemapAutomaticSelectionTarget],
        revalidatedTargets: [WorkspaceCodemapAutomaticSelectionTarget],
        sourceIDs: [UUID],
        filesByID: [UUID: FileViewModel]
    ) -> [FileViewModel]? {
        guard revalidatedTargets == receiptTargets else { return nil }

        let sourceIDSet = Set(sourceIDs)
        var seenTargetFileIDs = Set<UUID>()
        var resolvedTargets: [FileViewModel] = []
        resolvedTargets.reserveCapacity(receiptTargets.count)
        for target in receiptTargets {
            guard !sourceIDSet.contains(target.fileID),
                  seenTargetFileIDs.insert(target.fileID).inserted,
                  let file = filesByID[target.fileID],
                  file.rootIdentifier == target.rootEpoch.rootID
            else { return nil }
            resolvedTargets.append(file)
        }
        return resolvedTargets
    }

    @MainActor
    private func rejectAutomaticCodemapPublicationForRetry() {
        resetAutoCodemapFiles([])
        autoCodemapReadinessRetryAvailable = true
        autoCodemapReadinessRetryPending = true
        autoCodemapPendingMarkers.removeAll()
    }

    /// UI/test compatibility snapshot of the current checkbox/slice/codemap mirror.
    /// Runtime consumers should read compose-tab `StoredSelection` through
    /// `WorkspaceSelectionCoordinator`, which flushes this pending UI mirror first.
    @MainActor
    func snapshotSelection() -> StoredSelection {
        let selectedPaths = selectedFiles.map(\.standardizedFullPath)
        var slicesByPath: [String: [LineRange]] = [:]
        for file in selectedFiles {
            if let ranges = selectionSlicesByFileID[file.id], !ranges.isEmpty {
                slicesByPath[file.standardizedFullPath] = ranges
            }
        }
        return StoredSelection(
            selectedPaths: selectedPaths,
            manualCodemapPaths: manualCodemapFiles.map(\.standardizedFullPath),
            slices: slicesByPath,
            codemapAutoEnabled: codemapAutoEnabled
        )
    }

    @MainActor
    private func applySelectionSnapshot(paths: [String], allowEmpty: Bool) async {
        if paths.isEmpty && !allowEmpty { return }
        let foundFiles = await findFiles(atPaths: paths)
        let targetFiles = Array(foundFiles.values)
        let targetIDs = Set(targetFiles.map(\.id))
        let currentIDs = selectedFileIDs
        let idsToDeselect = currentIDs.subtracting(targetIDs)
        let idsToSelect = targetIDs.subtracting(currentIDs)
        guard !idsToDeselect.isEmpty || !idsToSelect.isEmpty else { return }

        let filesToDeselect = selectedFiles.filter { idsToDeselect.contains($0.id) }
        let filesToSelect = targetFiles.filter { idsToSelect.contains($0.id) }

        await applySelectionDelta(filesToDeselect, selecting: false)
        await applySelectionDelta(filesToSelect, selecting: true)
        guard !Task.isCancelled else { return }

        var parentIDs = Set<UUID>()
        var parents: [FolderViewModel] = []
        for file in filesToDeselect {
            if let parent = file.parentFolder, parentIDs.insert(parent.id).inserted {
                parents.append(parent)
            }
        }
        for file in filesToSelect {
            if let parent = file.parentFolder, parentIDs.insert(parent.id).inserted {
                parents.append(parent)
            }
        }

        guard !parents.isEmpty else { return }
        let chunkSize = 500
        var index = 0
        while index < parents.count {
            guard !Task.isCancelled else { return }
            let end = min(index + chunkSize, parents.count)
            for parent in parents[index ..< end] {
                recomputeAncestorStates(startingAt: parent)
            }
            index = end
            await Task.yield()
        }
    }

    @MainActor
    private func applySelectionDelta(_ files: [FileViewModel], selecting: Bool) async {
        guard !files.isEmpty else { return }
        let chunkSize = 500
        var index = 0
        while index < files.count {
            guard !Task.isCancelled else { return }
            let end = min(index + chunkSize, files.count)
            let chunk = files[index ..< end]
            performSelectionBatch {
                for file in chunk {
                    if selecting {
                        if !file.isChecked {
                            file.setIsChecked(true)
                        }
                    } else if file.isChecked {
                        file.setIsChecked(false)
                    }
                }
            }
            index = end
            await Task.yield()
        }
    }

    @MainActor
    func applyStoredSelection(_ stored: StoredSelection) async {
        #if DEBUG
            let applyStoredSelectionStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var applySelectionSnapshotDuration = "notMeasured"
        #endif
        autoCodemapSyncTask?.cancel()
        codemapAutoEnabled = false

        #if DEBUG
            let applySelectionSnapshotStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        await applySelectionSnapshot(paths: stored.selectedPaths, allowEmpty: true)
        #if DEBUG
            applySelectionSnapshotDuration = applySelectionSnapshotStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
            restorePerfRecorder.event(
                "selection.applyStoredSelection.selectionSnapshot",
                fields: [
                    "selectedPaths": "\(stored.selectedPaths.count)",
                    "duration": applySelectionSnapshotDuration
                ]
            )
        #endif

        resetAutoCodemapFiles([])
        let manualFilesByPath = await findFiles(
            atPaths: stored.manualCodemapPaths,
            profile: .mcpSelection
        )
        let selectedIDs = Set(selectedFiles.map(\.id))
        var manualFilesByFullPath: [String: FileViewModel] = [:]
        for file in manualFilesByPath.values {
            manualFilesByFullPath[file.standardizedFullPath] = file
        }
        var seenManualIDs = Set<UUID>()
        let orderedManualFiles = stored.manualCodemapPaths.compactMap { path -> FileViewModel? in
            let standardized = standardizedStoredSelectionPath(path)
            guard let file = manualFilesByFullPath[standardized],
                  !selectedIDs.contains(file.id),
                  seenManualIDs.insert(file.id).inserted
            else { return nil }
            return file
        }
        resetManualCodemapFiles(orderedManualFiles)

        let storedSlicePaths = Array(standardizedStoredSelectionSlices(stored.slices).keys)
        if !storedSlicePaths.isEmpty {
            _ = await findFiles(atPaths: storedSlicePaths, profile: .mcpSelection)
        }
        replaceInMemorySliceMirror(from: stored)

        codemapAutoEnabled = stored.codemapAutoEnabled
        if codemapAutoEnabled {
            scheduleAutoCodemapSync()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "selection.applyStoredSelection",
                fields: [
                    "selectedPaths": "\(stored.selectedPaths.count)",
                    "sliceFiles": "\(stored.slices.count)",
                    "codemapAutoEnabled": "\(stored.codemapAutoEnabled)",
                    "selectionSnapshotDuration": applySelectionSnapshotDuration,
                    "duration": applyStoredSelectionStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    @MainActor
    func computeSelectedIDs(from stored: StoredSelection) -> Set<UUID> {
        var ids = Set<UUID>()
        for rawPath in stored.selectedPaths {
            let standardized = standardizedStoredSelectionPath(rawPath)
            if let file = fileHierarchyIndex.filesByFullPath[standardized] {
                ids.insert(file.id)
            }
        }
        return ids
    }

    @MainActor
    func setFileAsFullContent(_ file: FileViewModel) {
        performSelectionBatch {
            if !file.isChecked {
                file.setIsChecked(true)
            }
        }

        removeSelectionSlices(forFileID: file.id)
        removeCodemapFile(file)
        requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
    }

    @MainActor
    func setFileAsCodemap(_ file: FileViewModel) {
        enterManualCodemapMode()
        performSelectionBatch {
            if file.isChecked {
                file.setIsChecked(false)
            }
        }
        removeSelectionSlices(forFileID: file.id)
        guard manualCodemapFileIDs.insert(file.id).inserted else { return }
        appendManualCodemapFile(file)
    }

    @MainActor
    func removeCodemapFile(_ file: FileViewModel) {
        if isAutoCodemapFile(file) {
            enterManualCodemapMode()
        }
        guard manualCodemapFileIDs.remove(file.id) != nil else { return }
        removeManualCodemapFiles { $0.id == file.id }
    }

    @MainActor
    func removeFileFromAllSelections(_ file: FileViewModel) {
        removeCodemapFile(file)

        performSelectionBatch {
            // Remove from selected files if present
            if file.isChecked {
                file.setIsChecked(false)
            }
            // Remove any slices for this file
            removeSelectionSlices(forFileID: file.id)
        }

        // Update parent folder states for UI consistency
        if let parent = file.parentFolder {
            recomputeAncestorStates(startingAt: parent)
        }
    }

    // MARK: - Incremental Cache Management
}
