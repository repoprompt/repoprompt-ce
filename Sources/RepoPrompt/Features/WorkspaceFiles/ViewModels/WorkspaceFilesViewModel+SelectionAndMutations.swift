import AppKit
import Combine
import Foundation
import RepoPromptDesignSystem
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
    func toggleFolder(_ folder: FolderViewModel, fromSearch: Bool = false) {
        guard !isLoading, folder.isValid else { return }

        // Flip the entire subtree in a single main-actor pass; no yielding.
        performSelectionBatch {
            let newState: CheckboxState = (folder.checkboxState == .unchecked) ? .checked : .unchecked
            setFolderStateOnSubtree(folder, newState: newState)
        }

        // One cheap recompute from this folder up to the root (O(depth)).
        recomputeAncestorStates(startingAt: folder)

        // Notify any listeners that the folder row can refresh UI affordances.
        folderRefreshPublisher.send(folder)
    }

    /**
     @MainActor
     func setFolderStateOnSubtree(_ folder: FolderViewModel, newState: CheckboxState) {
         var stack = [folder]
         while let current = stack.popLast() {
             for child in current.children {
                 switch child {
                 case .file(let fileVM):
                     fileVM.setIsChecked(newState == .checked)
                 case .folder(let subFolder):
                     stack.append(subFolder)
                 }
             }
             current.updateCheckboxStateImmediately(newState: newState)
         }
     }
     */
    @MainActor
    func setFolderStateOnSubtree(
        _ folder: FolderViewModel,
        newState: CheckboxState
    ) {
        var stack = [folder]
        while let current = stack.popLast() {
            for child in current.children {
                switch child {
                case let .file(fileVM):
                    let target = (newState == .checked)
                    // Avoid emitting onCheckStateChanged when the state is already correct
                    if fileVM.isChecked != target {
                        fileVM.setIsChecked(target)
                    }
                case let .folder(subFolder):
                    stack.append(subFolder)
                }
            }
            current.updateCheckboxStateImmediately(newState: newState)
        }
    }

    @MainActor
    private func setFolderStateToUncheckedOnlyWhereChecked(_ folder: FolderViewModel) {
        // Batch uncheck all checked files in the subtree
        performSelectionBatch {
            var stack: [FolderViewModel] = [folder]
            while let current = stack.popLast() {
                for child in current.children {
                    switch child {
                    case let .folder(subFolder):
                        stack.append(subFolder)
                    case let .file(childFile):
                        if childFile.isChecked {
                            childFile.setIsChecked(false)
                        }
                    }
                }
            }
        }

        // Fast O(depth) recompute up the chain instead of full recursive walk
        recomputeAncestorStates(startingAt: folder)
    }

    @MainActor
    private func updateFolderStates() {
        for rootFolder in rootFolders {
            _ = updateFolderStateRecursive(rootFolder)
        }
    }

    @MainActor
    func updateFolderStateRecursive(_ folder: FolderViewModel) -> CheckboxState {
        var visitedFolderIDs = Set<UUID>()
        return updateFolderStateRecursive(folder, visitedFolderIDs: &visitedFolderIDs)
    }

    @MainActor
    func updateFolderStateRecursive(
        _ folder: FolderViewModel,
        visitedFolderIDs: inout Set<UUID>
    ) -> CheckboxState {
        guard visitedFolderIDs.insert(folder.id).inserted else { return folder.checkboxState }
        var checkedCount = 0
        var uncheckedCount = 0
        var mixedCount = 0
        let totalCount = folder.children.count

        for child in folder.children {
            switch child {
            case let .file(fileVM):
                if fileVM.isChecked {
                    checkedCount += 1
                } else {
                    uncheckedCount += 1
                }
            case let .folder(folderVM):
                let childState = updateFolderStateRecursive(folderVM, visitedFolderIDs: &visitedFolderIDs)
                switch childState {
                case .checked:
                    checkedCount += 1
                case .unchecked:
                    uncheckedCount += 1
                case .mixed:
                    mixedCount += 1
                }
            }
        }

        let newState: CheckboxState = if mixedCount > 0 || (checkedCount > 0 && uncheckedCount > 0) {
            .mixed
        } else if checkedCount == totalCount, totalCount > 0 {
            .checked
        } else if uncheckedCount == totalCount, totalCount > 0 {
            .unchecked
        } else {
            .unchecked
        }

        folder.updateCheckboxStateImmediately(newState: newState)
        return newState
    }

    @MainActor
    func clearSelection(persistWorkspace: Bool = false) async {
        _ = try? await setSelectionSlices(entries: [], mode: .set, persistWorkspace: false)
        clearCheckedFilesOnly()
        finalizeSelectionClear(persistWorkspace: persistWorkspace)
    }

    @MainActor
    private func clearCheckedFilesOnly() {
        let filesToUncheck = selectedFiles

        // Batch all deselections into a single mutation & cache update
        performSelectionBatch {
            for file in filesToUncheck {
                file.setIsChecked(false)
            }
        }

        // Recompute only affected ancestor chains (unique parents)
        var seen = Set<UUID>()
        var parents: [FolderViewModel] = []
        for file in filesToUncheck {
            if let p = file.parentFolder, seen.insert(p.id).inserted {
                parents.append(p)
            }
        }
        for parent in parents {
            recomputeAncestorStates(startingAt: parent)
        }
    }

    @MainActor
    private func finalizeSelectionClear(persistWorkspace: Bool) {
        selectionClearedPublisher.send()
        autoCodemapSyncTask?.cancel()
        resetAutoCodemapFiles([])
        resetManualCodemapFiles([])
        codemapAutoEnabled = true

        guard persistWorkspace else { return }
        requestWorkspaceSaveDebounced()
    }

    @MainActor
    func requestWorkspaceSaveDebounced(delayNanoseconds: UInt64 = 150_000_000) {
        workspaceManager?.markWorkspaceDirty()
        workspaceSaveDebounceTask?.cancel()
        workspaceSaveDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self else { return }
            guard !Task.isCancelled else { return }
            workspaceManager?.pollAndSaveState(source: .workspaceFilesDebouncedSelectionSave)
            workspaceSaveDebounceTask = nil
        }
    }

    func findFullPath(for relativePath: String) -> String? {
        for rootFolder in rootFolders {
            if let fullPath = searchForFile(withRelativePath: relativePath, in: rootFolder, currentPath: rootFolder.fullPath) {
                return fullPath
            }
        }
        return nil
    }

    private func searchForFile(
        withRelativePath relativePath: String,
        in folder: FolderViewModel,
        currentPath: String
    ) -> String? {
        var visitedFolderIDs = Set<UUID>()
        return searchForFile(
            withRelativePath: relativePath,
            in: folder,
            currentPath: currentPath,
            visitedFolderIDs: &visitedFolderIDs
        )
    }

    private func searchForFile(
        withRelativePath relativePath: String,
        in folder: FolderViewModel,
        currentPath: String,
        visitedFolderIDs: inout Set<UUID>
    ) -> String? {
        guard visitedFolderIDs.insert(folder.id).inserted else { return nil }
        for child in folder.children {
            switch child {
            case let .file(file):
                if file.relativePath == relativePath {
                    return file.fullPath
                }
            case let .folder(subFolder):
                let newPath = (currentPath as NSString).appendingPathComponent(subFolder.name)
                if let path = searchForFile(
                    withRelativePath: relativePath,
                    in: subFolder,
                    currentPath: newPath,
                    visitedFolderIDs: &visitedFolderIDs
                ) {
                    return path
                }
            }
        }
        return nil
    }

    @MainActor
    private func clearFolderSelectionRecursive(_ folder: FolderViewModel) {
        var visitedFolderIDs = Set<UUID>()
        var stack: [FolderViewModel] = [folder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            for child in current.children {
                switch child {
                case let .folder(childFolder):
                    stack.append(childFolder)
                case let .file(childFile):
                    childFile.setIsChecked(false)
                }
            }
        }
    }

    private func updateSelectedFiles() async {
        let selected = await withTaskGroup(of: [FileViewModel].self) { group in
            for folder in self.rootFolders {
                group.addTask {
                    await self.getAllSelectedFiles(in: folder)
                }
            }

            var allSelected: [FileViewModel] = []
            for await folderSelected in group {
                allSelected.append(contentsOf: folderSelected)
            }
            return allSelected
        }

        // Keep both collections consistent
        let newIDs = Set(selected.map(\.id))
        commitSelectionState(selected, newIDs)
    }

    func isFileSelected(_ requestedPath: String) -> Bool {
        let trimmedRequest = requestedPath.trimmingCharacters(in: .whitespacesAndNewlines)

        // Gather the fullPaths of all currently selected files
        let selectedFullPaths = selectedFiles.map(\.fullPath)

        // Use your String extension’s findClosestPath method to see if any match
        if let _ = String.findClosestPath(trimmedRequest, among: selectedFullPaths) {
            return true
        }
        return false
    }

    @MainActor
    private func getAllSelectedFiles(in folder: FolderViewModel) async -> [FileViewModel] {
        var files: [FileViewModel] = []
        var visitedFolderIDs = Set<UUID>()
        var stack: [FolderViewModel] = [folder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            for child in current.children {
                switch child {
                case let .file(file) where file.isChecked:
                    files.append(file)
                case let .folder(subFolder):
                    stack.append(subFolder)
                default:
                    break
                }
            }
        }
        return files
    }

    @MainActor
    func updateParentFolders(for item: any FileSystemItemViewModel) async {
        if let fileVM = item as? FileViewModel {
            var curFolder = fileVM.parentFolder
            while let folder = curFolder {
                folder.updateCheckboxStateImmediately()
                curFolder = folder.parent
            }
        } else if let folderVM = item as? FolderViewModel {
            var curFolder = folderVM.parent
            while let parentFolder = curFolder {
                parentFolder.updateCheckboxStateImmediately()
                curFolder = parentFolder.parent
            }
        }
    }

    func findParentFolder(for item: any FileSystemItemViewModel) async -> FolderViewModel? {
        for rootFolder in rootFolders {
            if let parent = await findParentFolderRecursive(rootFolder, item) {
                return parent
            }
        }
        return nil
    }

    private func findParentFolderRecursive(_ folder: FolderViewModel, _ item: any FileSystemItemViewModel) async -> FolderViewModel? {
        var visitedFolderIDs = Set<UUID>()
        var stack: [FolderViewModel] = [folder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            for child in current.children {
                switch child {
                case let .folder(childFolder):
                    if childFolder.id == item.id {
                        return current
                    }
                    stack.append(childFolder)
                case let .file(childFile):
                    if childFile.id == item.id {
                        return current
                    }
                }
            }
        }
        return nil
    }

    private func createFileThroughWorkspaceStore(
        rootFolder: FolderViewModel,
        correctedPath: String,
        content: String
    ) async throws {
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootFolder.standardizedFullPath] else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(rootFolder.standardizedFullPath)'.")
        }
        try await workspaceFileContextStore.createFile(
            rootID: workspaceRoot.id,
            relativePath: correctedPath,
            content: content
        )
    }

    private func editFileThroughWorkspaceStore(
        rootPath: String,
        correctedPath: String,
        newContent: String
    ) async throws {
        let rootKey = StandardizedPath.absolute(rootPath)
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey] else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(rootKey)'.")
        }
        try await workspaceFileContextStore.editFile(
            rootID: workspaceRoot.id,
            relativePath: correctedPath,
            newContent: newContent
        )
    }

    private func moveFileThroughWorkspaceStore(
        rootFolder: FolderViewModel,
        oldRel: String,
        newRel: String
    ) async throws {
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootFolder.standardizedFullPath] else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(rootFolder.standardizedFullPath)'.")
        }
        try await workspaceFileContextStore.moveFile(
            rootID: workspaceRoot.id,
            from: oldRel,
            to: newRel
        )
    }

    private func deleteFileThroughWorkspaceStore(
        rootPath: String,
        correctedPath: String
    ) async throws {
        let rootKey = StandardizedPath.absolute(rootPath)
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey] else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(rootKey)'.")
        }
        try await workspaceFileContextStore.deleteFile(rootID: workspaceRoot.id, relativePath: correctedPath)
    }

    private func moveItemToTrashThroughWorkspaceStore(
        rootPath: String,
        correctedPath: String
    ) async throws {
        let rootKey = StandardizedPath.absolute(rootPath)
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey] else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(rootKey)'.")
        }
        try await workspaceFileContextStore.moveItemToTrash(rootID: workspaceRoot.id, relativePath: correctedPath)
    }

    func createFile(atRelativePath userPath: String, content: String, selectAfterCreate: Bool = true) async throws {
        let selectedPaths = Set(selectedFiles.map(\.fullPath))
        guard let creationResult = await workspaceFileContextStore.findCreationPath(
            userPath: userPath,
            selectedFileFullPaths: selectedPaths
        ) else {
            // Provide workspace-aware context
            let msg: String
            if visibleRootFolders.isEmpty {
                msg = "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
            } else {
                let roots = visibleRootFolders.map(\.name).joined(separator: ", ")
                msg = "Could not resolve a destination within the current workspace for '\(userPath)'. Loaded roots: \(roots). Use 'manage_workspaces' to switch to a workspace containing this path, or ensure the path is inside one of these folders."
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        // Find the actual root folder from our list
        let standardizedCreationRootPath = (creationResult.rootFolder.fullPath as NSString).standardizingPath
        guard let rootFolder = rootFolders.first(where: { $0.standardizedFullPath == standardizedCreationRootPath }) else {
            let msg = "Internal error: computed creation root is not currently loaded."
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        let correctedPath = creationResult.componentsToCreate.joined(separator: "/")

        // Insert canonical key BEFORE the FS operation to avoid race with incoming FSEvents.
        let creationKey = makeCreationKey(rootFullPath: rootFolder.fullPath, relPath: correctedPath)
        if selectAfterCreate {
            newlyCreatedFilePaths.insert(creationKey)
        }
        do {
            try await createFileThroughWorkspaceStore(
                rootFolder: rootFolder,
                correctedPath: correctedPath,
                content: content
            )
        } catch {
            // Roll back the marker on failure to avoid stale selection entries.
            if selectAfterCreate {
                newlyCreatedFilePaths.remove(creationKey)
            }
            throw error
        }
    }

    enum CreatePathResolutionPolicy {
        case literalPreferredIfStronger
        case canonicalAliasFirst
    }

    @MainActor
    func writeFileFromTool(
        userPath: String,
        content: String,
        ifExists: String,
        selectAfterCreate: Bool,
        pathResolutionPolicy: CreatePathResolutionPolicy = .literalPreferredIfStronger
    ) async throws {
        let resolverRoots = visibleRootFolders.map {
            CreatePathPreflight.Root(id: $0.id, name: $0.name, fullPath: $0.fullPath)
        }

        let preflight: CreatePathPreflight.Result
        do {
            // Use relaxed mode: allow relative paths without alias if they can be resolved unambiguously
            preflight = try CreatePathPreflight.validate(
                userPath: userPath,
                visibleRoots: resolverRoots,
                mode: .allowImplicitRootIfUnambiguous
            )
        } catch let error as CreatePathPreflight.Error {
            switch error {
            case .emptyPath:
                throw FileManagerError.fileSystemServiceNotFoundWithContext("path is required for file creation.")
            case let .ambiguousAlias(alias, matchingRoots):
                let rendered = matchingRoots.map(\.renderedLabel).joined(separator: "; ")
                throw FileManagerError.fileSystemServiceNotFoundWithContext(
                    "Ambiguous root alias '\(alias)'. It matches multiple loaded roots: \(rendered). " +
                        "Use an absolute path or rename roots so aliases are unique."
                )
            case let .missingAliasWithMultipleRoots(loadedRoots):
                // This case should no longer be thrown in relaxed mode, but keep for safety
                let rootsList = loadedRoots.map(\.renderedLabel).joined(separator: "; ")
                throw FileManagerError.fileSystemServiceNotFoundWithContext(
                    "Multiple workspace roots are loaded; new files must use either an absolute path inside a loaded root " +
                        "(e.g., '/path/to/root/new_file.swift') or a root-alias prefixed path 'RootName/...'. " +
                        "Loaded roots: \(rootsList)"
                )
            }
        }

        let standardizedInput = preflight.normalizedPath
        let policy = ifExists.lowercased()
        if policy != "overwrite", policy != "error" {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "Invalid if_exists value '\(ifExists)'. Use 'error' or 'overwrite'."
            )
        }

        if pathResolutionPolicy == .literalPreferredIfStronger, let literalCreateResult = resolvedLiteralCreateResult(
            for: standardizedInput,
            preflight: preflight
        ) {
            try await writeFileFromTool(
                usingResolvedCreationResult: literalCreateResult,
                userPath: userPath,
                content: content,
                ifExistsPolicy: policy,
                selectAfterCreate: selectAfterCreate
            )
            return
        }

        // Safety: if the target is an existing folder, fail fast.
        if findFolder(atPath: standardizedInput) != nil {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("'\(userPath)' resolves to a folder. Provide a file path.")
        }

        // Existing file: overwrite or error.
        if await fileExistsStrictly(atPath: standardizedInput) {
            if policy == "overwrite" {
                try await editFile(atRelativePath: standardizedInput, newContent: content)
                return
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext("path already exists: \(userPath)")
        }

        // Check if we need unambiguous resolution (multi-root + relative + no alias prefix)
        let needsUnambiguousResolution =
            !preflight.isAbsolute &&
            preflight.aliasCheck == .notPrefixed &&
            visibleRootFolders.count > 1

        if needsUnambiguousResolution {
            // Use the new unambiguous resolution path
            try await createFileFromToolUnambiguously(
                atUserPath: standardizedInput,
                content: content,
                selectAfterCreate: selectAfterCreate
            )
        } else {
            // Standard creation path (single root, absolute path, or alias-prefixed)
            try await createFile(atRelativePath: standardizedInput, content: content, selectAfterCreate: selectAfterCreate)
        }
    }

    @MainActor
    private func writeFileFromTool(
        usingResolvedCreationResult creationResult: FileCreationResult,
        userPath: String,
        content: String,
        ifExistsPolicy: String,
        selectAfterCreate: Bool
    ) async throws {
        let correctedPath = creationResult.componentsToCreate.joined(separator: "/")
        let absolutePath = StandardizedPath.join(
            standardizedRoot: creationResult.rootFolder.rootPath,
            standardizedRelativePath: correctedPath
        )

        switch existingItemKind(atAbsolutePath: absolutePath) {
        case .folder:
            throw FileManagerError.fileSystemServiceNotFoundWithContext("'\(userPath)' resolves to a folder. Provide a file path.")
        case .file:
            if ifExistsPolicy == "overwrite" {
                try await editFileFromTool(atPath: absolutePath, newContent: content)
                return
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext("path already exists: \(userPath)")
        case nil:
            break
        }

        try await performCreateFromResult(
            creationResult: creationResult,
            content: content,
            selectAfterCreate: selectAfterCreate
        )
    }

    /// Creates a file with unambiguous root resolution for multi-root workspaces.
    /// Used when the user provides a relative path without a root alias.
    @MainActor
    private func createFileFromToolUnambiguously(
        atUserPath userPath: String,
        content: String,
        selectAfterCreate: Bool
    ) async throws {
        let selectedPaths = Set(selectedFiles.map(\.fullPath))
        guard let resolution = await workspaceFileContextStore.resolveCreationPath(
            userPath: userPath,
            rootScope: .visibleWorkspace,
            selectedFileFullPaths: selectedPaths,
            mode: .requireUnambiguous
        ) else {
            // Could not resolve within workspace
            let roots = visibleRootFolders.map(\.name).joined(separator: ", ")
            let msg = "Could not resolve a destination within the current workspace for '\(userPath)'. " +
                "Loaded roots: \(roots). Use 'manage_workspaces' to switch to a workspace containing this path, " +
                "or ensure the path is inside one of these folders."
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        switch resolution {
        case let .ambiguous(candidateRootPaths):
            // Multiple roots match equally - ask user to disambiguate
            let rootNames = candidateRootPaths.compactMap { path -> String? in
                visibleRootFolders.first { $0.fullPath == path }?.name
            }
            let candidates = rootNames.isEmpty
                ? candidateRootPaths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
                : rootNames.joined(separator: ", ")

            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                "Path '\(userPath)' could match multiple workspace roots: \(candidates). " +
                    "Please disambiguate using 'RootName/\(userPath)' or provide an absolute path."
            )

        case let .unique(creationResult):
            // Unambiguous - proceed with creation using the resolved result
            try await performCreateFromResult(
                creationResult: creationResult,
                content: content,
                selectAfterCreate: selectAfterCreate
            )
        }
    }

    /// Executes file creation using a pre-resolved FileCreationResult.
    @MainActor
    private func performCreateFromResult(
        creationResult: FileCreationResult,
        content: String,
        selectAfterCreate: Bool
    ) async throws {
        // Find the actual root folder from our list
        let standardizedCreationRootPath = (creationResult.rootFolder.fullPath as NSString).standardizingPath
        guard let rootFolder = rootFolders.first(where: { $0.standardizedFullPath == standardizedCreationRootPath }) else {
            let msg = "Internal error: computed creation root is not currently loaded."
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        let correctedPath = creationResult.componentsToCreate.joined(separator: "/")

        // Insert canonical key BEFORE the FS operation to avoid race with incoming FSEvents.
        let creationKey = makeCreationKey(rootFullPath: rootFolder.fullPath, relPath: correctedPath)
        if selectAfterCreate {
            newlyCreatedFilePaths.insert(creationKey)
        }
        do {
            try await createFileThroughWorkspaceStore(
                rootFolder: rootFolder,
                correctedPath: correctedPath,
                content: content
            )
        } catch {
            // Roll back the marker on failure to avoid stale selection entries.
            if selectAfterCreate {
                newlyCreatedFilePaths.remove(creationKey)
            }
            throw error
        }
    }

    // MARK: - Public file‑rename API

    @MainActor
    func renameFile(from oldPath: String, to newPath: String) async throws {
        let context = try await resolveMoveContext(oldPath: oldPath, newPath: newPath)
        let selectionKey = makeCreationKey(rootFullPath: context.rootFolder.fullPath, relPath: context.newRel)
        let oldAbs = StandardizedPath.join(
            standardizedRoot: context.rootFolder.standardizedFullPath,
            standardizedRelativePath: StandardizedPath.relative(context.oldRel)
        )
        let wasSelected = selectedFiles.contains { $0.standardizedFullPath == oldAbs }
        if wasSelected {
            newlyCreatedFilePaths.insert(selectionKey)
        }

        do {
            try await moveFileThroughWorkspaceStore(
                rootFolder: context.rootFolder,
                oldRel: context.oldRel,
                newRel: context.newRel
            )
        } catch {
            if wasSelected {
                newlyCreatedFilePaths.remove(selectionKey)
            }
            throw error
        }

        let standardizedRoot = context.rootFolder.standardizedFullPath
        await migrateSlicesForRename(rootPath: standardizedRoot, from: context.oldRel, to: context.newRel)
    }

    @MainActor
    func renameFileFromTool(oldPath: String, newPath: String) async throws {
        let context = try await resolveMoveContext(oldPath: oldPath, newPath: newPath)
        let selectionKey = makeCreationKey(rootFullPath: context.rootFolder.fullPath, relPath: context.newRel)
        let oldAbs = StandardizedPath.join(
            standardizedRoot: context.rootFolder.standardizedFullPath,
            standardizedRelativePath: StandardizedPath.relative(context.oldRel)
        )
        let wasSelected = selectedFiles.contains { $0.standardizedFullPath == oldAbs }
        if wasSelected {
            newlyCreatedFilePaths.insert(selectionKey)
        }

        let destAbs = StandardizedPath.join(
            standardizedRoot: context.rootFolder.standardizedFullPath,
            standardizedRelativePath: StandardizedPath.relative(context.newRel)
        )
        if fileHierarchyIndex.filesByFullPath[destAbs] != nil ||
            fileHierarchyIndex.foldersByFullPath[destAbs] != nil
        {
            if wasSelected {
                newlyCreatedFilePaths.remove(selectionKey)
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext("destination already exists: \(newPath)")
        }

        do {
            try await moveFileThroughWorkspaceStore(
                rootFolder: context.rootFolder,
                oldRel: context.oldRel,
                newRel: context.newRel
            )
        } catch {
            if wasSelected {
                newlyCreatedFilePaths.remove(selectionKey)
            }
            throw error
        }

        let standardizedRoot = context.rootFolder.standardizedFullPath
        await migrateSlicesForRename(rootPath: standardizedRoot, from: context.oldRel, to: context.newRel)
    }

    @MainActor
    private func resolveMoveContext(
        oldPath: String,
        newPath: String
    ) async throws -> (rootFolder: FolderViewModel, oldRel: String, newRel: String) {
        // 1) Locate the source file through the store-owned path lookup
        let normalizedOld = normalizeUserInputPath(oldPath)
        if let issue = exactPathResolutionIssue(for: normalizedOld, kind: .file) {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                PathResolutionIssueRenderer.message(for: issue)
            )
        }
        guard let oldLocation = await pathLocation(
            normalizedOld,
            exactMatchOnly: true
        ) else {
            let msg: String
            if visibleRootFolders.isEmpty {
                msg = "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
            } else {
                let roots = visibleRootFolders.map(\.name).joined(separator: ", ")
                msg = "Cannot move/rename '\(oldPath)' because it is not inside any loaded folder in this window. Loaded roots: \(roots). Use 'manage_workspaces' to switch to a workspace containing this path."
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        let standardizedRoot = (oldLocation.rootPath as NSString).standardizingPath
        guard let rootFolder = rootFolders.first(where: { $0.standardizedFullPath == standardizedRoot }) else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext("Internal error: computed move root is not currently loaded.")
        }

        let normalizedNew = normalizeUserInputPath(newPath)
        let newRel = try resolveRelativePathInRootForMove(userPath: normalizedNew, root: rootFolder)

        return (rootFolder: rootFolder, oldRel: oldLocation.correctedPath, newRel: newRel)
    }

    // MARK: - Case‑insensitive helpers

    private func folderForFullPathCaseInsensitive(_ path: String) -> FolderViewModel? {
        let std = (path as NSString).standardizingPath
        // 1) fast exact hit
        if let exact = fileHierarchyIndex.foldersByFullPath[std] { return exact }
        // 2) fallback O(n) ‑ single pass, case‑folded compare
        let lower = std.lowercased()
        return fileHierarchyIndex
            .foldersByFullPath
            .first(where: { $0.key.lowercased() == lower })?
            .value
    }

    /// Checks if a root folder contains a real subfolder with the given name.
    /// Used to disambiguate alias resolution: if `RootName/...` is given and the root
    /// actually contains a subfolder named `RootName`, we should NOT strip the first component.
    func rootHasRealSubfolder(named alias: String, under root: FolderViewModel) -> Bool {
        let subfolderPath = StandardizedPath.join(
            standardizedRoot: root.standardizedFullPath,
            standardizedRelativePath: StandardizedPath.relative(alias)
        )
        // Check in-memory index first (fast path)
        if folderForFullPathCaseInsensitive(subfolderPath) != nil {
            return true
        }
        // Fallback: check disk for folders not yet indexed (conservative)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: subfolderPath, isDirectory: &isDir) && isDir.boolValue
    }

    enum ExistingPathItemKind {
        case file
        case folder
    }

    func existingItemKind(atAbsolutePath path: String) -> ExistingPathItemKind? {
        let standardized = StandardizedPath.absolute(path)
        if folderForFullPathCaseInsensitive(standardized) != nil {
            return .folder
        }
        if fileHierarchyIndex.filesByFullPath[standardized] != nil {
            return .file
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir) else {
            return nil
        }
        return isDir.boolValue ? .folder : .file
    }

    private func deepestExistingFolderPrefixDepth(
        for components: [String],
        under root: FolderViewModel,
        baseRelativePath: String = ""
    ) -> Int {
        guard !components.isEmpty else { return 0 }
        var matchedDepth = 0
        var currentRelativePath = StandardizedPath.relative(baseRelativePath)
        for component in components {
            let nextRelativePath = currentRelativePath.isEmpty
                ? component
                : currentRelativePath + "/" + component
            let nextAbsolutePath = StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: nextRelativePath
            )
            guard case .folder = existingItemKind(atAbsolutePath: nextAbsolutePath) else {
                break
            }
            matchedDepth += 1
            currentRelativePath = nextRelativePath
        }
        return matchedDepth
    }

    /// Tool-create-specific literal-vs-alias override used by `writeFileFromTool`.
    /// This is intentionally richer than `WorkspaceAliasResolver.disambiguateRealSubpath`:
    /// it compares full existing directory-chain depth for alias-stripped and literal paths.
    /// Alias wins ties; literal only wins when structurally stronger.
    /// This protects `file_actions create` while letting other callers select
    /// `.canonicalAliasFirst` when they need historical behavior.
    private func resolvedLiteralCreateResult(
        for normalizedUserPath: String,
        preflight: CreatePathPreflight.Result
    ) -> FileCreationResult? {
        guard !preflight.isAbsolute else { return nil }
        guard case let .uniqueRoot(root, alias) = preflight.aliasCheck else { return nil }
        guard let rootVM = visibleRootFolders.first(where: { $0.id == root.id }) else { return nil }
        guard rootHasRealSubfolder(named: alias, under: rootVM) else { return nil }
        let literalBaseAbsolutePath = StandardizedPath.join(
            standardizedRoot: rootVM.standardizedFullPath,
            standardizedRelativePath: StandardizedPath.relative(alias)
        )
        let literalBaseRelativePath = folderForFullPathCaseInsensitive(literalBaseAbsolutePath)?.relativePath
            ?? StandardizedPath.relative(alias)

        let components = StandardizedPath.relative(normalizedUserPath)
            .split(separator: "/")
            .map(String.init)
        guard components.count >= 2 else { return nil }
        let remainderDirComponents = Array(components.dropFirst().dropLast())

        let aliasDepth = deepestExistingFolderPrefixDepth(
            for: remainderDirComponents,
            under: rootVM
        )
        let literalDepth = 1 + deepestExistingFolderPrefixDepth(
            for: remainderDirComponents,
            under: rootVM,
            baseRelativePath: literalBaseRelativePath
        )
        guard literalDepth > aliasDepth else { return nil }

        let literalPrefixComponents = StandardizedPath.relative(literalBaseRelativePath)
            .split(separator: "/")
            .map(String.init)
        let literalComponents = literalPrefixComponents + Array(components.dropFirst())
        return FileCreationResult(
            rootFolder: FrozenFolderRecord(from: rootVM),
            componentsToCreate: literalComponents
        )
    }

    @MainActor
    private func resolveRelativePathInRootForMove(
        userPath: String,
        root: FolderViewModel
    ) throws -> String {
        let normalized = normalizeUserInputPath(userPath)
        let sourceRoot = MovePathResolver.Root(id: root.id, name: root.name, fullPath: root.fullPath)
        let visibleRoots = visibleRootFolders.map {
            MovePathResolver.Root(id: $0.id, name: $0.name, fullPath: $0.fullPath)
        }

        do {
            return try MovePathResolver.resolveRelativePathInRoot(
                userPath: normalized,
                sourceRoot: sourceRoot,
                visibleRoots: visibleRoots
            )
        } catch let error as MovePathResolver.Error {
            switch error {
            case .emptyDestination:
                throw FileManagerError.fileSystemServiceNotFoundWithContext("Destination path is required for move/rename.")
            case .destinationOutsideRoot:
                throw FileManagerError.fileSystemServiceNotFoundWithContext(
                    "Move destination must remain inside the source root: \(root.name) → \(root.fullPath)."
                )
            case let .ambiguousAlias(alias, matchingRoots):
                let rendered = matchingRoots.map(\.renderedLabel).joined(separator: "; ")
                throw FileManagerError.fileSystemServiceNotFoundWithContext(
                    "Ambiguous root alias '\(alias)'. It matches multiple loaded roots: \(rendered). " +
                        "Use an absolute path or rename roots so aliases are unique."
                )
            case let .crossRootAlias(alias, resolvedRoot):
                throw FileManagerError.fileSystemServiceNotFoundWithContext(
                    "Move destinations must remain in the source root. You provided an alias for a different root: '\(alias)' → \(resolvedRoot.fullPath)."
                )
            }
        }
    }

    // Static flag to control logging
    #if DEBUG
        static var isLoggingEnabled: Bool = true
    #else
        static var isLoggingEnabled: Bool = false
    #endif

    func makeCreationKey(rootFullPath: String, relPath: String) -> String {
        let rootStd = StandardizedPath.absolute(rootFullPath).lowercased()
        let relStd = StandardizedPath.relative(relPath).lowercased()
        return rootStd + "|" + relStd
    }

    /// Returns the *top‑level* root folder that should own the new file,
    /// together with the **relative path components** that still need to be
    /// created inside that root.
    ///
    /// The routine now performs *two* scans per root:
    ///   1. starting at component‑index 0 (the normal case)
    ///   2. starting at component‑index 1  ➜  "ignore the 1st component"
    ///
    /// Whichever of the two yields the deeper match is kept.
    /// Finally, all roots are compared and the best overall candidate is
    /// returned.  If two (or more) roots tie after all heuristics, `nil` is
    /// returned so the caller can ask the user to disambiguate.
    /// Optimised lookup: try the absolute-path index first (O(1));
    /// fall back to the legacy DFS only if the index misses.
    ///
    /// - Parameter relativePath: path **relative to the repo root** (no leading "/").
    func findFolderRecursive(
        in folder: FolderViewModel,
        relativePath: String
    ) -> FolderViewModel? {
        // ❶ Fast path – absolute-path index
        if !relativePath.isEmpty {
            let absPath = (
                (folder.rootPath as NSString)
                    .appendingPathComponent(relativePath) as NSString
            )
            .standardizingPath
            if let hit = fileHierarchyIndex.foldersByFullPath[absPath] {
                return hit // ✅ O(1)
            }
        }

        // ❷ Slow path – depth-first search (only during early loads)
        var visitedFolderIDs = Set<UUID>()
        var stack: [FolderViewModel] = [folder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            if current.relativePath == relativePath { return current }
            for child in current.children {
                if case let .folder(sub) = child {
                    stack.append(sub)
                }
            }
        }
        return nil
    }

    /// Search for a folder path among all root folders
    func findFolderRecursive(inAnyRoot path: String) -> FolderViewModel? {
        for root in rootFolders {
            if let foundFolder = findFolderRecursive(in: root, relativePath: path) {
                return foundFolder
            }
        }
        return nil
    }

    func editFile(atRelativePath relativePath: String, newContent: String) async throws {
        try await editFileInternal(
            atPath: relativePath,
            newContent: newContent,
            profile: .uiAssisted,
            exactMatchOnly: false
        )
    }

    @MainActor
    func editFileFromTool(atPath path: String, newContent: String) async throws {
        try await editFileInternal(
            atPath: path,
            newContent: newContent,
            profile: .mcpRead,
            exactMatchOnly: true
        )
    }

    @MainActor
    private func editFileInternal(
        atPath path: String,
        newContent: String,
        profile: PathLocateProfile,
        exactMatchOnly: Bool
    ) async throws {
        let normalizedPath = normalizeUserInputPath(path)
        if case .uiAssisted = profile {
            // Keep UI flows permissive.
        } else if isExplicitSystemPath(normalizedPath) {
            let msg: String
            if visibleRootFolders.isEmpty {
                msg = "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
            } else {
                let roots = visibleRootFolders.map(\.name).joined(separator: ", ")
                msg = "Cannot edit '\(path)' because it is not inside any loaded folder in this window. Loaded roots: \(roots). Use 'manage_workspaces' to switch to a workspace containing this path."
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        } else if let issue = exactPathResolutionIssue(for: normalizedPath, kind: .file) {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                PathResolutionIssueRenderer.message(for: issue)
            )
        }
        guard let location = await pathLocation(
            normalizedPath,
            exactMatchOnly: exactMatchOnly,
            profile: profile
        ) else {
            let msg: String
            if visibleRootFolders.isEmpty {
                msg = "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
            } else {
                let roots = visibleRootFolders.map(\.name).joined(separator: ", ")
                msg = "Cannot edit '\(path)' because it is not inside any loaded folder in this window. Loaded roots: \(roots). Use 'manage_workspaces' to switch to a workspace containing this path."
            }
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        let correctedPath = location.correctedPath

        do {
            try await editFileThroughWorkspaceStore(
                rootPath: location.rootPath,
                correctedPath: correctedPath,
                newContent: newContent
            )
            if let file = await findFile(
                atPath: correctedPath,
                rootIdentifier: location.rootIdentifier
            ) {
                await file.updateContent(newContent)
            } else {
                throw FileSystemError.fileNotFound
            }
        } catch {
            throw FileSystemError.failedToEditFile(error)
        }
    }

    func deleteFile(atRelativePath relativePath: String) async throws {
        let context = try await resolveDeleteContext(userPath: relativePath)
        do {
            try await deleteFileThroughWorkspaceStore(
                rootPath: context.rootPath,
                correctedPath: context.correctedPath
            )
        } catch {
            throw FileSystemError.failedToDeleteFile(error)
        }
    }

    func trashFileFromTool(atPath path: String) async throws {
        let context = try await resolveDeleteContext(userPath: path, requiresAbsoluteForToolDelete: true)
        do {
            try await moveItemToTrashThroughWorkspaceStore(
                rootPath: context.rootPath,
                correctedPath: context.correctedPath
            )
        } catch {
            throw FileSystemError.failedToDeleteFile(error)
        }
    }

    private func resolveDeleteContext(
        userPath: String,
        requiresAbsoluteForToolDelete: Bool = false
    ) async throws -> (rootPath: String, correctedPath: String) {
        let normalizedPath = normalizeUserInputPath(userPath)
        guard !requiresAbsoluteForToolDelete || normalizedPath.hasPrefix("/") else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                deletePathRejectionMessage(for: userPath, normalizedPath: normalizedPath)
            )
        }
        guard let location = await pathLocation(normalizedPath, exactMatchOnly: true) else {
            throw FileManagerError.fileSystemServiceNotFoundWithContext(
                deletePathRejectionMessage(for: userPath, normalizedPath: normalizedPath)
            )
        }

        return (rootPath: location.rootPath, correctedPath: location.correctedPath)
    }

    @MainActor
    func deleteAbsolutePathRequiredMessage(for userPath: String) -> String {
        deletePathRejectionMessage(for: userPath, normalizedPath: normalizeUserInputPath(userPath))
    }

    @MainActor
    private func deletePathRejectionMessage(for userPath: String, normalizedPath: String) -> String {
        let trimmedInput = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else {
            return "Path is required for file deletion. file_actions.delete requires a true absolute filesystem path."
        }
        if StandardizedPath.containsNUL(trimmedInput) {
            return PathResolutionIssueRenderer.message(for: .invalidPathCharacters(
                input: trimmedInput,
                reason: "embedded NUL (\\0) characters are not allowed"
            ))
        }

        let standardizedPath = (normalizedPath as NSString).standardizingPath
        let loadedRootRefs = allWorkspaceRoots()
        guard !loadedRootRefs.isEmpty else {
            return "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
        }

        func absolutePath(root: WorkspaceRootRef, relativePath: String) -> String {
            StandardizedPath.join(
                standardizedRoot: root.standardizedFullPath,
                standardizedRelativePath: StandardizedPath.relative(relativePath)
            )
        }

        func exactOnlySuffix() -> String {
            " file_actions.delete is exact and non-fuzzy; it does not accept relative, root-qualified, leading-slash root-alias, or _git_data alias paths for deletion."
        }

        func absoluteOnlyMessage(kind: String, suggestion: String? = nil) -> String {
            var message = "Cannot delete '\(userPath)' because \(kind). file_actions.delete requires a true absolute filesystem path inside a loaded root."
            if let suggestion, !suggestion.isEmpty {
                message += " Use: \(suggestion)"
            } else {
                message += " Use get_file_tree with type='roots' to list loaded root absolute paths, then pass the full absolute path to the item."
            }
            message += exactOnlySuffix()
            return message
        }

        if !standardizedPath.hasPrefix("/") {
            if let explicitSystemPath = resolveExplicitSystemPath(trimmedInput) {
                return absoluteOnlyMessage(
                    kind: "it is a supplemental/system-root alias, not a true absolute path",
                    suggestion: explicitSystemPath.standardizedAbsolutePath
                )
            }

            switch WorkspaceAliasResolver.resolve(
                userPath: standardizedPath,
                roots: loadedRootRefs,
                options: RootAliasOptions(
                    requireRemainder: false,
                    allowCompatibilityAlias: true,
                    disambiguateRealSubpath: false
                )
            ) {
            case let .ambiguous(alias, matchingRoots):
                return PathResolutionIssueRenderer.message(for: .ambiguousAlias(alias: alias, matchingRoots: matchingRoots)) + " file_actions.delete requires a true absolute filesystem path."
            case let .bareRoot(root, _):
                return absoluteOnlyMessage(
                    kind: "it is a root-qualified display alias, not a true absolute path",
                    suggestion: root.standardizedFullPath
                )
            case let .prefixed(root, _, remainder):
                return absoluteOnlyMessage(
                    kind: "it is a root-qualified display alias, not a true absolute path",
                    suggestion: absolutePath(root: root, relativePath: remainder)
                )
            case .notAliasPrefixed:
                if visibleRootFolders.count == 1, let root = visibleWorkspaceRoots().first {
                    return absoluteOnlyMessage(
                        kind: "it is a relative/display path, not a true absolute path",
                        suggestion: absolutePath(root: root, relativePath: standardizedPath)
                    )
                }
                return absoluteOnlyMessage(kind: "it is a relative/display path, not a true absolute path")
            }
        }

        if let leadingSlashAlias = resolveLeadingSlashRootAlias(from: standardizedPath, requireRemainder: false) {
            switch leadingSlashAlias {
            case let .ambiguous(alias, matchingRoots):
                return PathResolutionIssueRenderer.message(for: .ambiguousAlias(alias: alias, matchingRoots: matchingRoots)) + " file_actions.delete requires a true absolute filesystem path, not a leading-slash root alias."
            case let .bareRoot(root, _):
                return absoluteOnlyMessage(
                    kind: "it looks like a leading-slash root alias ('/RootName/...'), not a true absolute filesystem path",
                    suggestion: root.standardizedFullPath
                )
            case let .prefixed(root, _, remainder):
                return absoluteOnlyMessage(
                    kind: "it looks like a leading-slash root alias ('/RootName/...'), not a true absolute filesystem path",
                    suggestion: absolutePath(root: root, relativePath: remainder)
                )
            case .notAliasPrefixed:
                break
            }
        }

        if let loadedRoot = loadedRootRefs
            .filter({ root in
                standardizedPath == root.standardizedFullPath
                    || standardizedPath.hasPrefix(root.standardizedFullPath.hasSuffix("/") ? root.standardizedFullPath : root.standardizedFullPath + "/")
            })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        {
            let rootKind = rootFolders.first(where: { $0.id == loadedRoot.id })?.isSystemRoot == true
                ? "loaded supplemental/system root"
                : "loaded root"
            let existsOnDisk = FileManager.default.fileExists(atPath: standardizedPath)
            let existenceDetail = existsOnDisk
                ? "The path appears to exist on disk, but it is not indexed/resolved in this workspace window."
                : "No indexed file or folder exists at that exact path."
            return "Cannot delete '\(userPath)' because it is inside \(rootKind) \(loadedRoot.renderedLabel), but RepoPrompt could not resolve an exact file or folder there. \(existenceDetail) Verify the true absolute path, refresh/reload the workspace if the item was just created, and retry. file_actions.delete is exact and non-fuzzy."
        }

        return PathResolutionIssueRenderer.message(for: .pathOutsideWorkspace(input: userPath, visibleRoots: loadedRootRefs)) + " file_actions.delete only deletes true absolute paths inside loaded roots."
    }

    /// Bulk version that efficiently handles multiple paths
    @MainActor
    func findFiles(
        atPaths relativePaths: [String],
        profile: PathLocateProfile = .uiAssisted,
        rootScopeOverride: LookupRootScope? = nil,
        materializeMissing: Bool = true
    ) async -> [String: FileViewModel] {
        var results: [String: FileViewModel] = [:]
        var pathsNeedingMatcher: [(original: String, normalized: String)] = []
        let lookupScope = effectiveLookupRootScope(for: profile, override: rootScopeOverride)

        for original in relativePaths {
            let normalized = normalizeUserInputPath(original)
            guard !normalized.isEmpty else { continue }
            if allowsExplicitSystemPathResolution(for: profile),
               let explicitResolution = resolveExplicitSystemPath(normalized)
            {
                if let hit = fileHierarchyIndex.filesByFullPath[explicitResolution.standardizedAbsolutePath] {
                    results[original] = hit
                } else if materializeMissing,
                          let record = await workspaceFileContextStore.file(
                              rootID: explicitResolution.root.id,
                              relativePath: explicitResolution.standardizedRelativePath
                          ),
                          let materialized = await materializeFileViewModel(record: record)
                {
                    results[original] = materialized
                }
                continue
            }
            if profile == .mcpRead || profile == .mcpSearchScope,
               let explicitResolution = resolveExplicitSystemPath(normalized)
            {
                if let hit = fileHierarchyIndex.filesByFullPath[explicitResolution.standardizedAbsolutePath] {
                    results[original] = hit
                } else if materializeMissing,
                          let record = await workspaceFileContextStore.file(
                              rootID: explicitResolution.root.id,
                              relativePath: explicitResolution.standardizedRelativePath
                          ),
                          let materialized = await materializeFileViewModel(record: record)
                {
                    results[original] = materialized
                }
                continue
            }
            if shouldPreflightDeterministicLookup(for: profile),
               exactPathResolutionIssue(for: normalized, kind: .file, rootScope: lookupScope) != nil
            {
                continue
            }

            if !normalized.hasPrefix("/") {
                switch resolveVisibleRootAlias(normalized, requireRemainder: true, disambiguateRealSubpath: false) {
                case let .prefixed(root, _, remainder):
                    let abs = ((root.standardizedFullPath as NSString).appendingPathComponent(remainder) as NSString).standardizingPath
                    if let hit = fileHierarchyIndex.filesByFullPath[abs] {
                        results[original] = hit
                        continue
                    }
                    let literalMatches = literalRelativeFileMatches(for: normalized)
                    if literalMatches.count == 1, let hit = literalMatches.first {
                        results[original] = hit
                        continue
                    }
                    pathsNeedingMatcher.append((original: original, normalized: normalized))
                    continue
                case .ambiguous:
                    if shouldPreflightDeterministicLookup(for: profile) {
                        continue
                    }
                    pathsNeedingMatcher.append((original: original, normalized: normalized))
                    continue
                case .notAliasPrefixed, .bareRoot:
                    break
                }

                if let hit = findFileByRelativePath(normalized, scope: lookupScope) {
                    results[original] = hit
                    continue
                }
            }

            if normalized.hasPrefix("/") {
                let stdAbs = (normalized as NSString).standardizingPath
                if let hit = fileHierarchyIndex.filesByFullPath[stdAbs] {
                    results[original] = hit
                    continue
                }
            }

            pathsNeedingMatcher.append((original: original, normalized: normalized))
        }

        guard !pathsNeedingMatcher.isEmpty else { return results }

        let selectedPaths = Set(selectedFiles.map(\.fullPath))
        let lookupRequests = pathsNeedingMatcher.map { pair in
            WorkspacePathLookupRequest(
                userPath: pair.normalized,
                profile: profile,
                rootScope: lookupScope,
                selectedFileFullPaths: selectedPaths
            )
        }
        let lookupResults = await workspaceFileContextStore.lookupPaths(lookupRequests)

        for (originalPath, normalizedPath) in pathsNeedingMatcher {
            guard let lookup = lookupResults[normalizedPath], let lookupFile = lookup.file else { continue }
            if let fileVM = fileHierarchyIndex.filesByFullPath[lookupFile.standardizedFullPath] {
                results[originalPath] = fileVM
            } else if materializeMissing,
                      let materialized = await materializeFileViewModel(record: lookupFile)
            {
                results[originalPath] = materialized
            }
        }

        return results
    }

    /// Convenience method for backward compatibility
    @MainActor
    func findFile(atPath relativePath: String) async -> FileViewModel? {
        await findFile(atPath: relativePath, rootIdentifier: nil)
    }
}
