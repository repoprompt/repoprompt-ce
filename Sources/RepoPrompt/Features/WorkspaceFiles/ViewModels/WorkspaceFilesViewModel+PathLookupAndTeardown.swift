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
    // MARK: – Helpers for expanding relative paths into absolute candidates

    /// ─────────────────────────────────────────────────────────────────────────────
    @MainActor
    func absolutePathCandidates(forRelativePath relPath: String) -> [String] {
        absolutePathCandidates(forRelativePath: relPath, scope: .allLoaded)
    }

    @MainActor
    func absolutePathCandidates(
        forRelativePath relPath: String,
        scope: LookupRootScope
    ) -> [String] {
        let standardizedRelativePath = StandardizedPath.relative(relPath)
        let roots = roots(in: scope)
        return roots.map { root in
            StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: standardizedRelativePath
            )
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: - Selection Management Helpers

    /// ─────────────────────────────────────────────────────────────────────────────
    /// Unified helper to drop all selections under a given folder path.
    /// Keeps selectedFiles and selectedFileIDs in sync.
    @MainActor
    func dropSelections(underFolderFullPath folderFullPath: String) {
        guard !selectedFiles.isEmpty else { return }
        let standardizedFolderFullPath = StandardizedPath.absolute(folderFullPath)
        let toRemoveIDs = Set(
            selectedFiles
                .lazy
                .filter { StandardizedPath.isDescendant($0.standardizedFullPath, of: standardizedFolderFullPath) }
                .map(\.id)
        )
        guard !toRemoveIDs.isEmpty else { return }
        _ = removeSelectedIDs(toRemoveIDs)
    }

    // MARK: - Path resolution helpers

    // ─────────────────────────────────────────────────────────────────────────────

    // MARK: - Helper for AI Response Processing

    /// Refreshes a specific path in our index by checking disk.
    /// `relativePath`     – path **relative to `root`** (no leading "/")
    /// If the folder hierarchy or the file is not yet represented in the UI it
    /// gets created and inserted on-the-fly.
    @MainActor
    private func refreshSpecificPath(
        _ relativePath: String,
        inRoot root: FolderViewModel
    ) async {
        // ────────────────────── sanity checks ──────────────────────
        let trimmedRel = relativePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRel.isEmpty else { return }

        // Split once, we need both the folder path & file name.
        let comps = trimmedRel.split(separator: "/").map(String.init)
        guard comps.last != nil else { return }
        let folderPath = comps.dropLast().joined(separator: "/") // may be ""

        // Absolute path on disk (standardised for *all* map look-ups)
        let absPathRaw = (root.fullPath as NSString).appendingPathComponent(trimmedRel)
        let absPath = (absPathRaw as NSString).standardizingPath

        // ────────────────────── 1) Ensure folder chain ──────────────
        if !folderPath.isEmpty {
            // createMissingParentFolder builds *all* missing ancestors and
            // attaches them to the tree as needed.
            createMissingParentFolder(parentPath: folderPath, under: root)
        }

        // Retrieve the (now guaranteed) owner folder
        let ownerFolderAbs = folderPath.isEmpty
            ? root.fullPath
            : (
                (root.fullPath as NSString).appendingPathComponent(folderPath)
                    as NSString
            ).standardizingPath

        guard fileHierarchyIndex.foldersByFullPath[ownerFolderAbs] != nil else {
            // Defensive – creation failed for some reason; bail out.
            return
        }

        // ────────────────────── 2) Ensure file VM exists ────────────
        if fileHierarchyIndex.filesByFullPath[absPath] == nil,
           FileManager.default.fileExists(atPath: absPath)
        {
            // Delegates to the same helper used by live FSEvent handling so all
            // bookkeeping (indexing, auto-scan, selection batch, etc.) is performed
            // exactly once in a single place.
            await handleNewFile(
                relativePath: trimmedRel,
                onRootFolder: root
            )
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // MARK: – FileSystemService lookup by user path

    // ─────────────────────────────────────────────────────────────────────────────

    /// Resolves a user-provided path to a PathLocation through the store-owned path matcher.
    @MainActor
    func pathLocation(
        _ userPath: String,
        exactMatchOnly: Bool = false,
        profile: PathLocateProfile? = nil,
        rootScopeOverride: LookupRootScope? = nil
    ) async -> PathLocation? {
        let normalizedUserPath = normalizeUserInputPath(userPath)
        let resolvedProfile = exactMatchOnly ? PathLocateProfile.moveSourceExact : (profile ?? .uiAssisted)
        let lookupScope = effectiveLookupRootScope(for: resolvedProfile, override: rootScopeOverride)
        if allowsExplicitSystemPathResolution(for: resolvedProfile),
           let explicitLocation = explicitSystemPathLocation(normalizedUserPath)
        {
            return explicitLocation
        }
        if !exactMatchOnly,
           resolvedProfile == .mcpRead || resolvedProfile == .mcpSearchScope,
           let explicitLocation = explicitSystemPathLocation(normalizedUserPath)
        {
            return explicitLocation
        }
        if shouldPreflightDeterministicLookup(for: resolvedProfile),
           exactPathResolutionIssue(for: normalizedUserPath, kind: .either, rootScope: lookupScope) != nil
        {
            return nil
        }

        let selectedPaths = Set(selectedFiles.map(\.fullPath))
        guard let result = await workspaceFileContextStore.lookupPath(
            WorkspacePathLookupRequest(
                userPath: normalizedUserPath,
                profile: resolvedProfile,
                rootScope: lookupScope,
                selectedFileFullPaths: selectedPaths
            )
        ) else {
            return nil
        }

        let standardizedLocationRoot = (result.location.rootPath as NSString).standardizingPath
        let rootIdentifier = rootFolders.first { folder in
            folder.standardizedFullPath == standardizedLocationRoot
        }?.id

        return PathLocation(
            rootPath: result.location.rootPath,
            correctedPath: result.location.correctedPath,
            rootIdentifier: rootIdentifier
        )
    }

    func shouldPreflightDeterministicLookup(for profile: PathLocateProfile) -> Bool {
        switch profile {
        case .uiAssisted, .createBestEffort, .createRequireUnambiguous:
            false
        case .mcpRead, .mcpSelection, .mcpSearchScope, .moveSourceExact:
            true
        }
    }

    func absolutePath(rootPath: String, correctedPath: String) -> String {
        PathLocation(rootPath: rootPath, correctedPath: correctedPath, rootIdentifier: nil).absolutePath
    }

    func absolutePath(for location: PathLocation) -> String {
        absolutePath(rootPath: location.rootPath, correctedPath: location.correctedPath)
    }

    func resolveFile(rootPath: String, correctedPath: String) -> FileViewModel? {
        findFileByFullPath(absolutePath(rootPath: rootPath, correctedPath: correctedPath))
    }

    func resolveFile(at location: PathLocation) -> FileViewModel? {
        resolveFile(rootPath: location.rootPath, correctedPath: location.correctedPath)
    }

    func resolveFolder(rootPath: String, correctedPath: String) -> FolderViewModel? {
        findFolderByFullPath(absolutePath(rootPath: rootPath, correctedPath: correctedPath))
    }

    func resolveFolder(at location: PathLocation) -> FolderViewModel? {
        resolveFolder(rootPath: location.rootPath, correctedPath: location.correctedPath)
    }

    private func makeServiceResult(
        folder: FolderViewModel?,
        file: FileViewModel?
    ) -> PathLocation? {
        let itemFullPath = folder?.fullPath ?? file?.fullPath ?? ""
        let standardizedPath = (itemFullPath as NSString).standardizingPath

        // Find the matching root by checking if the path is under any loaded store root.
        let matchingRoot = workspaceFileContextRootsByRootKey.keys
            .filter { standardizedPath.isDescendant(of: $0) || standardizedPath == $0 }
            .max(by: { $0.count < $1.count })

        guard let rootKey = matchingRoot, workspaceFileContextRootsByRootKey[rootKey] != nil else {
            print("Error: WorkspaceFileContextStore root not found for \(itemFullPath)")
            return nil
        }

        let rootIdentifier = rootFolders.first { $0.standardizedFullPath == rootKey }?.id

        if let f = file {
            return PathLocation(rootPath: rootKey, correctedPath: f.relativePath, rootIdentifier: rootIdentifier)
        } else if let f = folder {
            return PathLocation(rootPath: rootKey, correctedPath: f.relativePath, rootIdentifier: rootIdentifier)
        }
        return nil
    }

    @MainActor
    private func findExactFileMatch(for relativePath: String) -> FileViewModel? {
        let standardizedRel = (relativePath as NSString).standardizingPath
        for absPath in absolutePathCandidates(forRelativePath: standardizedRel) {
            if let vm = fileHierarchyIndex.filesByFullPath[absPath] {
                return vm
            }
        }
        return nil
    }

    private func findFilesByName(_ fileName: String, in folder: FolderViewModel) -> [FileViewModel] {
        let normalizedFileName = (fileName as NSString).lastPathComponent
        let standardizedFileName = (normalizedFileName as NSString).standardizingPath
        let lowercaseFileName = standardizedFileName.lowercased()

        var matches: [FileViewModel] = []
        let directFiles: [FileViewModel] = folder.children.compactMap { child in
            if case let .file(file) = child {
                return file
            }
            return nil
        }
        var visitedFolderIDs = Set<UUID>()
        var stack: [FolderViewModel] = [folder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            for child in current.children {
                switch child {
                case let .file(file):
                    let fileNameToCompare = (file.name as NSString).lastPathComponent
                    let standardizedFileNameToCompare = (fileNameToCompare as NSString).standardizingPath
                    if standardizedFileNameToCompare.lowercased() == lowercaseFileName {
                        matches.append(file)
                    }
                case let .folder(subFolder):
                    stack.append(subFolder)
                }
            }
        }

        if matches.isEmpty {
            for file in directFiles {
                let fileNameToCompare = (file.name as NSString).lastPathComponent
                let standardizedFileNameToCompare = (fileNameToCompare as NSString).standardizingPath
                if standardizedFileNameToCompare.isSimilar(to: standardizedFileName, threshold: 0.9) {
                    matches.append(file)
                }
            }
        }

        return matches
    }

    /// Toggles a single file while routing the change through the batching
    /// helpers, guaranteeing no duplicate IDs end up in `selectedFiles`.
    func setFileToggled(_ file: FileViewModel, isToggled: Bool) {
        performSelectionBatch {
            // Skip work when the file is already in the requested state
            guard file.isChecked != isToggled else { return }
            file.setIsChecked(isToggled) // onCheckStateChanged updates Sets
        }
    }

    // MARK: - Lightweight ancestor recompute (O(depth), non-recursive)

    @MainActor
    func recomputeAncestorStates(startingAt start: FolderViewModel) {
        var current: FolderViewModel? = start
        var seen = Set<UUID>() // defensive against cycles
        while let folder = current, seen.insert(folder.id).inserted {
            // Recompute based on *direct* children only. This is cheap and
            // correct because leaf states (files / immediate subfolders) were
            // already set during the batch.
            folder.updateCheckboxStateImmediately()
            current = folder.parent
        }
    }

    @MainActor
    func recomputeAncestorStates(startingAtFolders folders: [FolderViewModel]) {
        guard !folders.isEmpty else { return }
        var seen = Set<UUID>()
        for start in folders {
            var current: FolderViewModel? = start
            while let folder = current, seen.insert(folder.id).inserted {
                folder.updateCheckboxStateImmediately()
                current = folder.parent
            }
        }
    }

    @MainActor
    func toggleFile(_ file: FileViewModel, fromSearch: Bool = false) {
        // Compute the target state once
        let target = !file.isChecked

        // Centralized toggle that coalesces selection updates via performSelectionBatch
        performSelectionBatch {
            // Use the setter that does NOT bubble on each file to avoid repeated recomputes
            setFileToggled(file, isToggled: target)
        }

        // Recompute ancestor checkbox states once (fast local recompute at each level)
        if !fromSearch, let parent = file.parentFolder {
            recomputeAncestorStates(startingAt: parent)
        }
    }

    func getSelectedFiles() -> [FileViewModel] {
        rootFolders.flatMap { folder in
            getAllFiles(in: folder).filter { selectedFileIDs.contains($0.id) }
        }
    }

    private func getAllFiles(in folder: FolderViewModel) -> [FileViewModel] {
        gatherAllFileViewModels(in: folder)
    }

    @MainActor
    func unloadRootFolder(_ folder: FolderViewModel) async {
        let signpost = WorkspaceFilesExitPerf.begin("unloadRootFolder")
        defer { WorkspaceFilesExitPerf.end("unloadRootFolder", signpost) }
        let stdRoot = folder.standardizedFullPath
        // Remove selections under this folder before removing hierarchy
        dropRootReferenceSelectionState(rootID: folder.id, rootPath: folder.fullPath, rootKey: stdRoot, shell: folder)

        // Drop any queued events for this root and invalidate stale watcher ingress.
        let rootKey = rootKey(forPath: folder.fullPath)
        invalidateRootLoadToken(forRootKey: rootKey)
        _ = advanceRootReplayIngressGeneration(forRootKey: rootKey)
        await workspaceFileContextStore.unregisterDeferredReplayRootGeneration(forRootKey: rootKey)

        detachRootReferences(rootID: folder.id, rootKey: rootKey, standardizedRootPath: stdRoot, shell: folder)
        await clearPathResolutionCaches()

        if let workspaceRoot = workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey) {
            await workspaceFileContextStore.unloadRoot(id: workspaceRoot.id)
        }

        finishRootReferenceTeardown(standardizedRootPath: stdRoot, removedShell: true)
    }

    /// Identity-pinned teardown of the root lifetime a caller observed. It handles a shell, a
    /// cached root reference, or an actor-only root, and never unloads a different lifetime just
    /// because it occupies the same path. It does not change workspace configuration: accepted
    /// intent already owns root membership. Path-based callers keep `unloadRootFolderPath(_:)`.
    @MainActor
    func unloadRootFolder(_ expected: WorkspaceRootRef, kind: WorkspaceRootKind) async -> RootUnloadOutcome {
        let rootKey = rootKey(forPath: expected.standardizedFullPath)
        while let flight = rootTeardownsByRootKey[rootKey] {
            // The same lifetime joins its flight; a different one waits, then observes again.
            if flight.expectedRootID == expected.id {
                return await flight.task.value
            }
            _ = await flight.task.value
        }
        let flightID = UUID()
        // The unstructured task completes admitted cleanup even if this caller is cancelled.
        let task = Task { @MainActor in
            await self.performRootTeardown(expected: expected, kind: kind, rootKey: rootKey, flightID: flightID)
        }
        // Registered before the task body's first suspension: the body cannot start on this
        // actor until the caller suspends below.
        rootTeardownsByRootKey[rootKey] = RootTeardownFlight(id: flightID, expectedRootID: expected.id, task: task)
        return await task.value
    }

    @MainActor
    private func performRootTeardown(
        expected: WorkspaceRootRef,
        kind: WorkspaceRootKind,
        rootKey: RootKey,
        flightID: UUID
    ) async -> RootUnloadOutcome {
        defer {
            if rootTeardownsByRootKey[rootKey]?.id == flightID {
                rootTeardownsByRootKey.removeValue(forKey: rootKey)
            }
        }
        let standardizedRootPath = expected.standardizedFullPath
        // The registered gate protects this read: no same-key loadFolder entrant can observe
        // shell state or claim a load token until this flight finishes. Store record identity is
        // read without a queryability filter so a nonqueryable expected root still unloads.
        let admitted = await workspaceFileContextStore.rootRecords(forRootFolderPaths: [standardizedRootPath]).first
        if let admitted, admitted.id != expected.id || admitted.kind != kind {
            return .superseded
        }
        // An absent expected root with a same-key load in flight may have an unpublished successor;
        // invalidating that load's token would strand its Store root without a shell.
        if admitted == nil, activeRootLoadCountByRootKey[rootKey] != nil {
            return .superseded
        }
        guard !rootKeyHasOtherLifetime(rootKey, expectedRootID: expected.id) else { return .superseded }

        // Synchronous invalidation and cleanup for the admitted or already-absent lifetime.
        invalidateRootLoadToken(forRootKey: rootKey)
        _ = advanceRootReplayIngressGeneration(forRootKey: rootKey)
        let shell = rootFolders.first { $0.standardizedFullPath == rootKey && $0.id == expected.id }
        dropRootReferenceSelectionState(rootID: expected.id, rootPath: standardizedRootPath, rootKey: rootKey, shell: shell)
        if workspaceFileContextRootsByRootKey[rootKey]?.id == expected.id {
            workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        }
        detachRootReferences(rootID: expected.id, rootKey: rootKey, standardizedRootPath: standardizedRootPath, shell: shell)

        await workspaceFileContextStore.unregisterDeferredReplayRootGeneration(forRootKey: rootKey)
        await clearPathResolutionCaches()
        #if DEBUG
            if let rootTeardownWillUnloadStoreRootHandler {
                await rootTeardownWillUnloadStoreRootHandler(rootKey, expected.id)
            }
        #endif

        // Re-read before the ID-only unload. A replacement always has a new UUID, so this unload
        // cannot remove it even if the observation is overtaken.
        let outcome: RootUnloadOutcome
        if let current = await workspaceFileContextStore.rootRecords(forRootFolderPaths: [standardizedRootPath]).first {
            if current.id == expected.id, current.kind == kind {
                await workspaceFileContextStore.unloadRoot(id: expected.id)
                outcome = .unloaded
            } else {
                outcome = .superseded
            }
        } else {
            outcome = .alreadyAbsent
        }
        if rootKeyHasOtherLifetime(rootKey, expectedRootID: expected.id) {
            // A replacement now owns the path-keyed slice and hierarchy state.
            if shell != nil {
                publishRootShellProjectionsChanged()
            }
        } else {
            finishRootReferenceTeardown(standardizedRootPath: standardizedRootPath, removedShell: shell != nil)
        }
        return outcome
    }

    /// True when a shell or cached root reference at this key belongs to another lifetime.
    @MainActor
    private func rootKeyHasOtherLifetime(_ rootKey: RootKey, expectedRootID: UUID) -> Bool {
        if let shell = rootFolders.first(where: { $0.standardizedFullPath == rootKey }), shell.id != expectedRootID {
            return true
        }
        if let cached = workspaceFileContextRootsByRootKey[rootKey], cached.id != expectedRootID {
            return true
        }
        if let preloaded = preloadedWorkspaceFileContextRootsByRootKey[rootKey], preloaded.id != expectedRootID {
            return true
        }
        return false
    }

    /// Selection, handled-generation and index state owned by one root lifetime. Shell work
    /// (expansion tracking and subtree index ownership) runs only when that shell exists.
    @MainActor
    private func dropRootReferenceSelectionState(rootID: UUID, rootPath: String, rootKey: RootKey, shell: FolderViewModel?) {
        appliedIndexProjectionHandledGenerationByRootID.removeValue(forKey: rootID)
        if let shell {
            unregisterExpansionTracking(for: shell)
        }
        dropSelections(underFolderFullPath: rootPath)
        normalizeSelectionState() // Ensure no orphan IDs remain after subtree removal
        if let shell {
            removeRootFolderReferences(shell)
        } else {
            removeRootOwnedIndexEntries(forRootKey: rootKey)
        }
    }

    /// Loaded-path, shell, persistence and preloaded-reference state for one root lifetime.
    /// Only the given shell and an ID-matching preloaded reference are removed.
    @MainActor
    private func detachRootReferences(rootID: UUID, rootKey: RootKey, standardizedRootPath: String, shell: FolderViewModel?) {
        // Prune the stale loaded-root cache
        rootShellLoadedPaths.remove(standardizedRootPath)
        // Remove the root folder from the list
        if let shell {
            removeRootFolders { $0.id == shell.id }
        }
        rootShellPersistenceKeysByRootKey.removeValue(forKey: rootKey)
        if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == rootID {
            preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        }
        // Mark snapshot cache as dirty and bump that root gen
        invalidateStaticSnapshot(forRootFullPath: standardizedRootPath)
    }

    /// Publication, slice and hierarchy-generation cleanup once the root is fully gone.
    @MainActor
    private func finishRootReferenceTeardown(standardizedRootPath: String, removedShell: Bool) {
        if removedShell {
            publishRootShellProjectionsChanged()
        }
        if currentSlicesByRoot.removeValue(forKey: standardizedRootPath) != nil {
            requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
        }
        // Remove per-root generation entry once the root is fully gone
        removeHierarchyGenerationEntry(forRootFullPath: standardizedRootPath)
    }

    /// Removes index entries a shell-less root still owns, for example after a partial load
    /// removed its shell without shared cleanup. Skips the global scan when nothing is owned.
    @MainActor
    private func removeRootOwnedIndexEntries(forRootKey rootKey: RootKey) {
        guard fileHierarchyIndex.folderPathsByRoot[rootKey] != nil else { return }
        let cleanup = rootReferenceCleanupPlan(forRootKey: rootKey)
        fileHierarchyIndex.removeOwnedEntries(
            forRootKey: cleanup.rootKey,
            folderPaths: cleanup.folderPaths,
            filePaths: cleanup.filePaths
        )
    }

    @MainActor
    func rootReferenceCleanupPlan(for folder: FolderViewModel) -> RootCleanupPlan {
        rootReferenceCleanupPlan(forRootKey: folder.standardizedFullPath)
    }

    @MainActor
    func rootReferenceCleanupPlan(forRootKey rootKey: String) -> RootCleanupPlan {
        let rootPrefix = rootKey
        if let ownedFolderPaths = fileHierarchyIndex.folderPathsByRoot[rootKey] {
            if let ownedFilePaths = fileHierarchyIndex.filePathsByRoot[rootKey] {
                #if DEBUG
                    if Self.isRootCleanupOwnershipIntegrityValidationEnabled {
                        let descendantFolderPaths = Set(fileHierarchyIndex.foldersByFullPath.keys.filter {
                            StandardizedPath.isDescendant($0, of: rootPrefix)
                        })
                        let descendantFilePaths = Set(fileHierarchyIndex.filesByFullPath.keys.filter {
                            StandardizedPath.isDescendant($0, of: rootPrefix)
                        })
                        if descendantFolderPaths != ownedFolderPaths || descendantFilePaths != ownedFilePaths {
                            return RootCleanupPlan(
                                rootKey: rootKey,
                                folderPaths: descendantFolderPaths,
                                filePaths: descendantFilePaths,
                                usedFallbackGlobalScan: true
                            )
                        }
                    }
                #endif
                return RootCleanupPlan(
                    rootKey: rootKey,
                    folderPaths: ownedFolderPaths,
                    filePaths: ownedFilePaths,
                    usedFallbackGlobalScan: false
                )
            }

            let descendantFolderPaths = Set(fileHierarchyIndex.foldersByFullPath.keys.filter {
                StandardizedPath.isDescendant($0, of: rootPrefix)
            })
            let descendantFilePaths = Set(fileHierarchyIndex.filesByFullPath.keys.filter {
                StandardizedPath.isDescendant($0, of: rootPrefix)
            })
            if descendantFilePaths.isEmpty {
                guard descendantFolderPaths == ownedFolderPaths else {
                    return RootCleanupPlan(
                        rootKey: rootKey,
                        folderPaths: descendantFolderPaths,
                        filePaths: descendantFilePaths,
                        usedFallbackGlobalScan: true
                    )
                }
                fileHierarchyIndex.filePathsByRoot[rootKey] = []
                return RootCleanupPlan(
                    rootKey: rootKey,
                    folderPaths: ownedFolderPaths,
                    filePaths: [],
                    usedFallbackGlobalScan: false
                )
            }
        }

        return RootCleanupPlan(
            rootKey: rootKey,
            folderPaths: Set(fileHierarchyIndex.foldersByFullPath.keys.filter {
                StandardizedPath.isDescendant($0, of: rootPrefix)
            }),
            filePaths: Set(fileHierarchyIndex.filesByFullPath.keys.filter {
                StandardizedPath.isDescendant($0, of: rootPrefix)
            }),
            usedFallbackGlobalScan: true
        )
    }

    /// Removes all index references for a given root folder's entire subtree.
    @MainActor
    func removeRootFolderReferences(_ folder: FolderViewModel) {
        let cleanup = rootReferenceCleanupPlan(for: folder)
        fileHierarchyIndex.removeOwnedEntries(
            forRootKey: cleanup.rootKey,
            folderPaths: cleanup.folderPaths,
            filePaths: cleanup.filePaths
        )
    }

    private func removeFileHierarchyIndexEntries(for folder: FolderViewModel) {
        var visitedFolderIDs = Set<UUID>()
        removeFileHierarchyIndexEntries(for: folder, visitedFolderIDs: &visitedFolderIDs)
    }

    private func removeFileHierarchyIndexEntries(
        for folder: FolderViewModel,
        visitedFolderIDs: inout Set<UUID>
    ) {
        guard visitedFolderIDs.insert(folder.id).inserted else { return }

        // Remove this folder from index
        fileHierarchyIndex.removeFolder(forKey: folder.standardizedFullPath)

        // Recurse through all children
        for child in folder.children {
            switch child {
            case let .folder(subFolder):
                removeFileHierarchyIndexEntries(for: subFolder, visitedFolderIDs: &visitedFolderIDs)
            case let .file(fileViewModel):
                fileHierarchyIndex.removeFile(forKey: fileViewModel.standardizedFullPath)
            }
        }
    }

    /// Snapshot of all file view models from the index (no tree traversal).
    func allFilesSnapshot(sorted: Bool = true) -> [FileViewModel] {
        let values = Array(fileHierarchyIndex.filesByFullPath.values)
        guard sorted else { return values }
        return values.sorted { $0.standardizedFullPath < $1.standardizedFullPath }
    }

    func fileViewModel(id: UUID) -> FileViewModel? {
        fileHierarchyIndex.filesByID[id]
    }

    func codemapPreview(for fileID: UUID) async -> WorkspaceCodemapUIPreviewDisposition {
        guard let file = fileHierarchyIndex.filesByID[fileID] else { return .revoked }
        let selectionRevision = selectionStateRevision
        let hierarchyRevision = hierarchyGenerationSignature
        let presentation: WorkspaceCodemapOperationPresentation
        do {
            let rootDisplayNames = await WorkspaceLookupContext(
                rootScope: .allLoaded,
                bindingProjection: nil
            ).logicalRootDisplayNamesByRootID(store: workspaceFileContextStore)
            presentation = try await WorkspaceCodemapPresentationCoordinator(
                store: workspaceFileContextStore
            ).presentation(
                for: .exact(fileIDs: [fileID], completeRootSet: false),
                rootScope: .allLoaded,
                logicalRootDisplayNamesByRootID: rootDisplayNames
            )
        } catch {
            if Task.isCancelled || error is CancellationError {
                return .revoked
            }
            let issue = WorkspaceCodemapOperationIssue.coordinationUnavailable
            return .unavailable(coverage: .unavailable([issue]), issues: [issue])
        }

        guard !Task.isCancelled,
              selectionStateRevision == selectionRevision,
              hierarchyGenerationSignature == hierarchyRevision,
              fileHierarchyIndex.filesByID[fileID] === file
        else { return .revoked }

        let snapshot = WorkspaceCodemapUIPresentationSnapshot(presentation)
        if let entry = snapshot.entriesByFileID[fileID] {
            return .ready(entry)
        }
        return .unavailable(coverage: snapshot.coverage, issues: snapshot.issues)
    }

    /// Recursively collect all FileViewModels from all root folders.
    func getAllFileViewModels() -> [FileViewModel] {
        var allFiles: [FileViewModel] = []
        for root in rootFolders {
            allFiles.append(contentsOf: gatherAllFileViewModels(in: root))
        }
        return allFiles
    }

    func getAllFileViewModels(in scope: LookupRootScope) -> [FileViewModel] {
        switch scope {
        case .allLoaded:
            return getAllFileViewModels()
        case .visibleWorkspace, .visibleWorkspacePlusGitData, .allLoadedExcludingGitData, .sessionBoundWorkspace,
             .validatedSessionBoundWorkspace:
            let allowedRoots = allowedRootPaths(in: scope)
            return allFilesSnapshot(sorted: false).filter {
                allowedRoots.contains($0.standardizedRootFolderPath)
            }
        }
    }

    /// 4) Helper to gather FileViewModels recursively
    private func gatherAllFileViewModels(in folder: FolderViewModel) -> [FileViewModel] {
        var visitedFolderIDs = Set<UUID>()
        return gatherAllFileViewModels(in: folder, visitedFolderIDs: &visitedFolderIDs)
    }

    private func gatherAllFileViewModels(
        in folder: FolderViewModel,
        visitedFolderIDs: inout Set<UUID>
    ) -> [FileViewModel] {
        guard visitedFolderIDs.insert(folder.id).inserted else { return [] }
        var collected: [FileViewModel] = []
        // Walk the folder's children
        for child in folder.children {
            switch child {
            case let .folder(subFolder):
                collected.append(contentsOf: gatherAllFileViewModels(in: subFolder, visitedFolderIDs: &visitedFolderIDs))
            case let .file(fileVM):
                collected.append(fileVM)
            }
        }
        return collected
    }

    @MainActor
    func getFilesRecursively(under folder: FolderViewModel) -> [FileViewModel] {
        gatherAllFileViewModels(in: folder)
    }

    /// Public API to handle window focus changes
    @MainActor
    func setWindowFocused(_ focused: Bool) {
        isWindowFocused = focused
        let routingVersion = advanceDeferredReplayRoutingVersion()
        let isReplayActive = isReplayingDeltas
        let store = workspaceFileContextStore
        Task { [weak self, store, focused, isReplayActive, routingVersion] in
            await store.updateDeferredReplayRoutingState(
                isWindowFocused: focused,
                isReplayActive: isReplayActive,
                routingVersion: routingVersion
            )
            guard focused, let self else { return }
            await flushPendingDeltas()
        }
    }

    // Helper to replay queued deltas once the app regains focus
    // MARK: – Window-focus replay

    @MainActor
    func flushPendingDeltas() async {
        guard !isReplayingDeltas else { return }
        await flushPendingDeltas(aggressive: false)
    }

    @MainActor
    func flushPendingDeltas(aggressive: Bool) async {
        while true {
            // If another replay is running:
            while true {
                if let existingTask = deltaReplayTask {
                    if aggressive {
                        // Wait for the existing replay to finish (no spin-wait)
                        await existingTask.value
                        continue // Re-check in case another started
                    } else {
                        // Non-aggressive path: do nothing if a replay is in progress
                        return
                    }
                }
                break
            }

            guard isWindowFocused || aggressive else { return }
            guard await workspaceFileContextStore.hasDeferredReplayPendingWork() || aggressive else { return }

            // Start a new replay
            let runID = UUID()
            deltaReplayRunID = runID
            isReplayingDeltas = true
            _ = advanceDeferredReplayRoutingVersion()
            await syncDeferredReplayRoutingState()

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await runDeltaReplay(aggressive: aggressive)
                // Only clear if this is still our run
                if deltaReplayRunID == runID {
                    deltaReplayTask = nil
                    deltaReplayRunID = nil
                    isReplayingDeltas = false
                    _ = advanceDeferredReplayRoutingVersion()
                    await syncDeferredReplayRoutingState()
                }
            }
            deltaReplayTask = task
            await task.value

            guard isWindowFocused, await workspaceFileContextStore.hasDeferredReplayPendingWork() else { return }
        }
    }

    /// Internal implementation of delta replay logic.
    @MainActor
    private func runDeltaReplay(aggressive: Bool) async {
        let signpost = RepoFileReplayPerf.begin("runDeltaReplay")
        defer { RepoFileReplayPerf.end("runDeltaReplay", signpost) }
        let pendingSnapshotAtStart = await workspaceFileContextStore.deferredReplayPendingWorkSnapshot()
        let pendingRootCountAtStart = pendingSnapshotAtStart.pendingRootCount
        let pendingDeltaCountAtStart = pendingSnapshotAtStart.pendingDeltaCount
        let baseChunkSize = aggressive ? 10000 : 100
        let baseInterChunkDelay: UInt64 = aggressive ? 0 : 32_000_000 // 32 ms
        let chunkSize: Int
        let interChunkDelay: UInt64
        #if DEBUG
            let totalStartMS = debugPerfTimestampMS()
            var preReplayServiceFlushes: [DeltaReplayPerfSample.ServiceFlushSample] = []
            var postReplayServiceFlushes: [DeltaReplayPerfSample.ServiceFlushSample] = []
            var replayedRoots: [RootReplayPerfSample] = []
            var rootPasses: [RootReplayPassPerfSample] = []
            var totalRootPassCount = 0
            var totalChunkCount = 0
            var totalRootPassFinalizeDurationMS = 0.0
            var totalCoalescedDeltaCount = 0
            var totalDiscardedDeltaCount = 0
            var totalCoalesceDurationMS = 0.0
            var totalPreparationDurationMS = 0.0
            var totalApplyAwaitDurationMS = 0.0
            var totalYieldDurationMS = 0.0
            var totalInterChunkSleepDurationMS = 0.0
            var totalDeltaLoopDurationMS = 0.0
            var totalFlushPendingInsertsDurationMS = 0.0
            var totalUpdateFolderStatesDurationMS = 0.0
            var totalIncrementalIndexCleanupDurationMS = 0.0
            var totalOnRootFoldersChangedDurationMS = 0.0
            var totalOnRootFoldersChangedInvocationCount = 0
            var totalSnapshotInvalidationCount = 0
            var totalDeltaAppliedPublisherInvocationCount = 0
            var totalReplaySliceRebaseBatchInvocationCount = 0
            var totalRebuildDurationMS = 0.0
            var totalSliceRebaseCandidateCount = 0
            var totalInvalidateSnapshotDurationMS = 0.0
            chunkSize = max(deltaReplayChunkSizeOverride ?? baseChunkSize, 1)
            interChunkDelay = deltaReplayInterChunkDelayNanosecondsOverride ?? baseInterChunkDelay
        #else
            chunkSize = baseChunkSize
            interChunkDelay = baseInterChunkDelay
        #endif
        var replayPassCount = 0

        #if DEBUG
            func recordCurrentReplaySample(
                passIndex: Int,
                chunkIndex: Int,
                chunkCount: Int,
                applyAwaitDurationMS: Double,
                yieldDurationMS: Double,
                yieldedAfterChunk: Bool,
                interChunkSleepDurationMS: Double
            ) {
                guard var sample = currentRootReplayPerfSample else { return }
                sample.passIndex = passIndex
                sample.chunkIndexInPass = chunkIndex
                sample.chunkCountInPass = chunkCount
                sample.applyAwaitDurationMS = applyAwaitDurationMS
                sample.yieldedAfterChunk = yieldedAfterChunk
                sample.yieldDurationMSAfterChunk = yieldDurationMS
                sample.interChunkSleepDurationMSAfterChunk = interChunkSleepDurationMS
                replayedRoots.append(sample)
                totalDeltaLoopDurationMS += sample.deltaLoopDurationMS
                totalFlushPendingInsertsDurationMS += sample.flushPendingInsertsDurationMS
                totalUpdateFolderStatesDurationMS += sample.updateFolderStatesDurationMS
                totalIncrementalIndexCleanupDurationMS += sample.incrementalIndexCleanupDurationMS
                totalRebuildDurationMS += sample.rebuildDurationMS ?? 0
                currentRootReplayPerfSample = nil
            }

            func recordReplayRootPassSample(_ sample: RootReplayPassPerfSample) {
                rootPasses.append(sample)
                totalRootPassFinalizeDurationMS += sample.finalizeDurationMS
                totalOnRootFoldersChangedDurationMS += sample.onRootFoldersChangedDurationMS
                totalOnRootFoldersChangedInvocationCount += sample.onRootFoldersChangedInvocationCount
                totalSnapshotInvalidationCount += sample.snapshotInvalidationCount
                totalDeltaAppliedPublisherInvocationCount += sample.deltaAppliedPublisherInvocationCount
                totalReplaySliceRebaseBatchInvocationCount += sample.sliceRebaseBatchInvocationCount
                totalSliceRebaseCandidateCount += sample.sliceRebaseCandidateCount
                totalInvalidateSnapshotDurationMS += sample.invalidateSnapshotDurationMS
            }
        #endif

        @MainActor
        func replayPreparedBatch(
            _ preparedBatch: PreparedFileSystemReplayBatch,
            passIndex: Int,
            allowInterChunkDelay: Bool
        ) async {
            #if DEBUG
                totalCoalescedDeltaCount += preparedBatch.coalescedDeltaCount
                totalDiscardedDeltaCount += preparedBatch.discardedDeltaCount
                totalCoalesceDurationMS += preparedBatch.coalesceDurationMS
                totalPreparationDurationMS += preparedBatch.preparationDurationMS
            #endif
            let chunkCountInPass = preparedBatch.chunks.count
            #if DEBUG
                totalChunkCount += chunkCountInPass
            #endif
            var accumulator = ReplayRootPassAccumulator(rootKey: preparedBatch.rootKey)
            for (chunkIndex, chunk) in preparedBatch.chunks.enumerated() {
                #if DEBUG
                    let applyAwaitStartMS = debugPerfTimestampMS()
                #endif
                await applyPreparedFileSystemDeltas(
                    chunk: chunk,
                    from: preparedBatch,
                    forRootKey: preparedBatch.rootKey,
                    accumulator: &accumulator
                )
                #if DEBUG
                    let applyAwaitDurationMS = debugPerfElapsedMS(since: applyAwaitStartMS)
                    totalApplyAwaitDurationMS += applyAwaitDurationMS
                    var yieldDurationMS = 0.0
                    var yieldedAfterChunk = false
                    var interChunkSleepDurationMS = 0.0
                #endif
                let hasMoreChunksInPass = chunkIndex < chunkCountInPass - 1
                #if DEBUG
                    let yieldStartMS = debugPerfTimestampMS()
                #endif
                await Task.yield()
                #if DEBUG
                    yieldedAfterChunk = true
                    yieldDurationMS = debugPerfElapsedMS(since: yieldStartMS)
                    totalYieldDurationMS += yieldDurationMS
                #endif
                if allowInterChunkDelay, hasMoreChunksInPass, interChunkDelay > 0 {
                    #if DEBUG
                        let sleepStartMS = debugPerfTimestampMS()
                    #endif
                    try? await Task.sleep(nanoseconds: interChunkDelay)
                    #if DEBUG
                        interChunkSleepDurationMS = debugPerfElapsedMS(since: sleepStartMS)
                        totalInterChunkSleepDurationMS += interChunkSleepDurationMS
                    #endif
                }
                #if DEBUG
                    recordCurrentReplaySample(
                        passIndex: passIndex,
                        chunkIndex: chunkIndex,
                        chunkCount: chunkCountInPass,
                        applyAwaitDurationMS: applyAwaitDurationMS,
                        yieldDurationMS: yieldDurationMS,
                        yieldedAfterChunk: yieldedAfterChunk,
                        interChunkSleepDurationMS: interChunkSleepDurationMS
                    )
                #endif
            }
            if let passSample = finalizeReplayRootPass(
                accumulator,
                passIndex: passIndex,
                chunkCount: chunkCountInPass
            ) {
                #if DEBUG
                    recordReplayRootPassSample(passSample)
                #endif
            }
        }

        if aggressive {
            let flushSamples = await workspaceFileContextStore.awaitAppliedIngressForAllRoots()
            #if DEBUG
                preReplayServiceFlushes.append(contentsOf: flushSamples.map {
                    .init(rootKey: $0.rootPath, pendingRawEventCountBeforeFlush: $0.pendingRawEventCountBeforeFlush)
                })
            #endif
            await Task.yield()
        }

        while true {
            replayPassCount += 1
            let preparedBatches = await workspaceFileContextStore.drainDeferredReplayPreparedBatches(
                preferredRootOrder: rootFolders.map(\.standardizedFullPath),
                chunkSize: chunkSize
            )
            if preparedBatches.isEmpty {
                await Task.yield()
                if await workspaceFileContextStore.hasDeferredReplayPendingWork() {
                    continue
                }
                break
            }
            for preparedBatch in preparedBatches {
                #if DEBUG
                    totalRootPassCount += 1
                #endif
                await replayPreparedBatch(
                    preparedBatch,
                    passIndex: replayPassCount,
                    allowInterChunkDelay: true
                )
            }
        }

        if aggressive {
            let flushSamples = await workspaceFileContextStore.awaitAppliedIngressForAllRoots()
            #if DEBUG
                postReplayServiceFlushes.append(contentsOf: flushSamples.map {
                    .init(rootKey: $0.rootPath, pendingRawEventCountBeforeFlush: $0.pendingRawEventCountBeforeFlush)
                })
            #endif
            await Task.yield()

            while true {
                replayPassCount += 1
                let preparedBatches = await workspaceFileContextStore.drainDeferredReplayPreparedBatches(
                    preferredRootOrder: rootFolders.map(\.standardizedFullPath),
                    chunkSize: chunkSize
                )
                if preparedBatches.isEmpty {
                    await Task.yield()
                    if await workspaceFileContextStore.hasDeferredReplayPendingWork() {
                        continue
                    }
                    break
                }
                for preparedBatch in preparedBatches {
                    #if DEBUG
                        totalRootPassCount += 1
                    #endif
                    await replayPreparedBatch(
                        preparedBatch,
                        passIndex: replayPassCount,
                        allowInterChunkDelay: false
                    )
                }
            }
        }

        #if DEBUG
            lastDeltaReplayPerfSample = DeltaReplayPerfSample(
                aggressive: aggressive,
                pendingRootCountAtStart: pendingRootCountAtStart,
                pendingDeltaCountAtStart: pendingDeltaCountAtStart,
                whileLoopPassCount: replayPassCount,
                totalRootPassCount: totalRootPassCount,
                totalChunkCount: totalChunkCount,
                totalRootPassFinalizeDurationMS: totalRootPassFinalizeDurationMS,
                totalCoalescedDeltaCount: totalCoalescedDeltaCount,
                totalDiscardedDeltaCount: totalDiscardedDeltaCount,
                totalCoalesceDurationMS: totalCoalesceDurationMS,
                totalPreparationDurationMS: totalPreparationDurationMS,
                totalApplyAwaitDurationMS: totalApplyAwaitDurationMS,
                totalYieldDurationMS: totalYieldDurationMS,
                totalInterChunkSleepDurationMS: totalInterChunkSleepDurationMS,
                totalDeltaLoopDurationMS: totalDeltaLoopDurationMS,
                totalFlushPendingInsertsDurationMS: totalFlushPendingInsertsDurationMS,
                totalUpdateFolderStatesDurationMS: totalUpdateFolderStatesDurationMS,
                totalIncrementalIndexCleanupDurationMS: totalIncrementalIndexCleanupDurationMS,
                totalOnRootFoldersChangedDurationMS: totalOnRootFoldersChangedDurationMS,
                totalOnRootFoldersChangedInvocationCount: totalOnRootFoldersChangedInvocationCount,
                totalSnapshotInvalidationCount: totalSnapshotInvalidationCount,
                totalDeltaAppliedPublisherInvocationCount: totalDeltaAppliedPublisherInvocationCount,
                totalReplaySliceRebaseBatchInvocationCount: totalReplaySliceRebaseBatchInvocationCount,
                totalRebuildDurationMS: totalRebuildDurationMS,
                totalSliceRebaseCandidateCount: totalSliceRebaseCandidateCount,
                totalInvalidateSnapshotDurationMS: totalInvalidateSnapshotDurationMS,
                preReplayServiceFlushes: preReplayServiceFlushes,
                postReplayServiceFlushes: postReplayServiceFlushes,
                replayedRoots: replayedRoots,
                rootPasses: rootPasses,
                totalDurationMS: debugPerfElapsedMS(since: totalStartMS)
            )
        #endif
    }

    @MainActor
    func unloadRootFolderPath(_ path: String) async {
        let stdURL = canonicalURL(for: path, assumingDirectory: true)
        await unloadRootFolder(for: stdURL)
    }

    func unloadAllRootFolders() async {
        let signpost = WorkspaceFilesExitPerf.begin("unloadAllRootFolders")
        defer { WorkspaceFilesExitPerf.end("unloadAllRootFolders", signpost) }
        await unloadAllRootFoldersFast(preservingRetainedLifetimes: false)
    }

    func detachAllRootFolderPresentations() async {
        await unloadAllRootFoldersFast(preservingRetainedLifetimes: true)
    }

    @MainActor
    private func unloadAllRootFoldersFast(preservingRetainedLifetimes: Bool) async {
        invalidateAllRootLoadTokens()
        currentFolderLoadingTask?.cancel()
        currentFolderLoadingTask = nil
        currentFolderLoadingTaskID = nil
        setIsLoading(false)

        // No longer need to clear ExpansionManager
        // Expansion state is stored directly in each FolderViewModel
        let roots = rootFolders
        let hadRoots = !roots.isEmpty
        let rootPaths = roots.map(\.fullPath)
        let workspaceRoots = Array(workspaceFileContextRootsByRootKey.values)
        let preloadedWorkspaceRoots = Array(preloadedWorkspaceFileContextRootsByRootKey.values)
        let storeRootsToUnload = workspaceRoots + preloadedWorkspaceRoots

        for rootPath in rootPaths {
            _ = advanceRootReplayIngressGeneration(forRootKey: rootKey(forPath: rootPath))
        }

        // Stop any replay/coalescing work before tearing down roots.
        deltaReplayTask?.cancel()
        deltaReplayTask = nil
        deltaReplayRunID = nil
        isReplayingDeltas = false
        _ = advanceDeferredReplayRoutingVersion()
        await syncDeferredReplayRoutingState()
        await workspaceFileContextStore.clearDeferredReplayBuffer()
        pendingChildInserts.removeAll()
        pendingInsertParents.removeAll()
        isInsertFlushScheduled = false

        for folder in roots {
            unregisterExpansionTracking(for: folder)
        }

        // Detach visible UI roots and clear UI-owned state before slow actor-store
        // teardown (watcher stop, index/codemap unload). This avoids the window where
        // rootFolders still reference roots whose store records are already gone.
        workspaceFileContextRootsByRootKey.removeAll()
        preloadedWorkspaceFileContextRootsByRootKey.removeAll()
        rootShellPersistenceKeysByRootKey.removeAll()
        removeAllRootFolders()
        folderBeingAdded = nil
        currentSlicesByRoot.removeAll()
        resetSelection() // Atomic selection reset
        setError(nil)
        fileHierarchyIndex.clearAll()
        fileHierarchyIndex = FileHierarchyIndex()
        appliedIndexProjectionHandledGenerationByRootID.removeAll(keepingCapacity: true)
        autoCodemapSyncTask?.cancel()
        autoCodemapSyncTask = nil
        resetAutoCodemapFiles([])
        resetManualCodemapFiles([])
        rootShellLoadedPaths.removeAll()
        rootHierarchyGenerations.removeAll()
        hierarchyGenerationSignature &+= 1
        invalidateStaticSnapshot(forRootFullPath: nil)
        await clearPathResolutionCaches()
        await Task.yield()

        if preservingRetainedLifetimes {
            await workspaceFileContextStore.detachRootPresentations(ids: storeRootsToUnload.map(\.id))
        } else {
            await workspaceFileContextStore.unloadRoots(ids: storeRootsToUnload.map(\.id))
        }

        // Identity-pinned teardowns own their Store unloads; join them before the final reset.
        while let teardown = rootTeardownsByRootKey.values.first {
            _ = await teardown.task.value
        }

        // Preserve a clean final state after actor cleanup and any unload events that
        // raced in from the store bridge.
        workspaceFileContextRootsByRootKey.removeAll()
        preloadedWorkspaceFileContextRootsByRootKey.removeAll()
        rootShellPersistenceKeysByRootKey.removeAll()
        removeAllRootFolders()
        folderBeingAdded = nil
        pendingChildInserts.removeAll()
        pendingInsertParents.removeAll()
        isInsertFlushScheduled = false
        currentSlicesByRoot.removeAll()
        resetSelection()
        fileHierarchyIndex.clearAll()
        fileHierarchyIndex = FileHierarchyIndex()
        appliedIndexProjectionHandledGenerationByRootID.removeAll(keepingCapacity: true)
        rootShellLoadedPaths.removeAll()
        rootHierarchyGenerations.removeAll()
        invalidateStaticSnapshot(forRootFullPath: nil)
        await clearPathResolutionCaches()
        if hadRoots {
            allFoldersUnloadedPublisher.send(())
        }
        publishRootShellProjectionsChanged()
    }
}
