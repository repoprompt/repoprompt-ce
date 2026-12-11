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
    // MARK: - Expansion Management

    /// Current set of expanded folders is kept in `expandedFolderPaths`
    /// Return snapshot of all expanded folders from the cached set
    func snapshotExpandedFolderFullPaths() -> [String] {
        Array(expandedFolderPaths)
    }

    /// Legacy name kept for call sites
    func gatherExpandedFolderPaths() -> [String] {
        snapshotExpandedFolderFullPaths()
    }

    /// Return cached expanded folder paths relative to their roots
    func gatherExpandedFolderPathsRelative() -> [String] {
        var results: [String] = []
        for path in expandedFolderPaths {
            if let root = rootFolders.first(where: { path.hasPrefix($0.standardizedFullPath) }) {
                var rel = String(path.dropFirst(root.standardizedFullPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
                results.append(rel)
            }
        }
        return results
    }

    /// Recursively register expansion tracking for the given folder and its subtree.
    func registerExpansionTracking(for folder: FolderViewModel) {
        var visitedFolderIDs = Set<UUID>()
        registerExpansionTracking(for: folder, visitedFolderIDs: &visitedFolderIDs)
    }

    func registerExpansionTracking(
        for folder: FolderViewModel,
        visitedFolderIDs: inout Set<UUID>
    ) {
        guard visitedFolderIDs.insert(folder.id).inserted else { return }
        if expansionSubscriptions[folder.id] == nil {
            if folder.isExpanded {
                expandedFolderPaths.insert(folder.standardizedFullPath)
            }
            expansionSubscriptions[folder.id] = folder.$isExpanded.sink { [weak self, weak folder] expanded in
                guard let self, let folder else { return }
                if expanded {
                    let inserted = expandedFolderPaths.insert(folder.standardizedFullPath).inserted
                    if inserted, !isApplyingExpansionState {
                        workspaceManager?.markWorkspaceDirty()
                    }
                } else if expandedFolderPaths.remove(folder.standardizedFullPath) != nil {
                    if !isApplyingExpansionState {
                        workspaceManager?.markWorkspaceDirty()
                    }
                }
            }
        }
        for child in folder.children {
            if case let .folder(subFolder) = child {
                registerExpansionTracking(for: subFolder, visitedFolderIDs: &visitedFolderIDs)
            }
        }
    }

    /// Remove any expansion tracking for the given folder subtree.
    func unregisterExpansionTracking(for folder: FolderViewModel) {
        var visitedFolderIDs = Set<UUID>()
        unregisterExpansionTracking(for: folder, visitedFolderIDs: &visitedFolderIDs)
    }

    @MainActor
    func adoptCanonicalFolderIDForStoreCorrelation(_ folder: FolderViewModel, canonicalID: UUID) {
        let oldID = folder.id
        guard oldID != canonicalID else { return }
        if let subscription = expansionSubscriptions.removeValue(forKey: oldID) {
            subscription.cancel()
        }
        let pendingChildren = pendingChildInserts.removeValue(forKey: oldID)
        let pendingParent = pendingInsertParents.removeValue(forKey: oldID)
        folder.adoptCanonicalIDForStoreCorrelation(canonicalID)
        fileHierarchyIndex.rekeyFolder(folder, from: oldID)
        if let pendingChildren {
            pendingChildInserts[canonicalID, default: []].append(contentsOf: pendingChildren)
        }
        if let pendingParent {
            pendingInsertParents[canonicalID] = pendingParent
        }
        registerExpansionTracking(for: folder)
    }

    func unregisterExpansionTracking(
        for folder: FolderViewModel,
        visitedFolderIDs: inout Set<UUID>
    ) {
        guard visitedFolderIDs.insert(folder.id).inserted else { return }
        expansionSubscriptions[folder.id]?.cancel()
        expansionSubscriptions.removeValue(forKey: folder.id)
        expandedFolderPaths.remove(folder.standardizedFullPath)
        for child in folder.children {
            if case let .folder(subFolder) = child {
                unregisterExpansionTracking(for: subFolder, visitedFolderIDs: &visitedFolderIDs)
            }
        }
    }

    /// Initialize expansion state from saved paths
    @MainActor
    func restoreExpansionState(from paths: [String]) async {
        #if DEBUG
            let restoreExpansionStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var restoreExpansionOutcome = "completed"
            var restoreExpansionTargetFolders = 0
            var restoreExpansionCollapseCount = 0
            var restoreExpansionExpandCount = 0
            var restoreExpansionDidChange = false
            defer {
                restorePerfRecorder.event(
                    "selection.restoreExpansion",
                    fields: [
                        "requestedPaths": "\(paths.count)",
                        "normalizedPaths": "\(paths.map { normalizeUserInputPath($0) }.count(where: { !$0.isEmpty }))",
                        "targetFolders": "\(restoreExpansionTargetFolders)",
                        "collapseCount": "\(restoreExpansionCollapseCount)",
                        "expandCount": "\(restoreExpansionExpandCount)",
                        "didChange": "\(restoreExpansionDidChange)",
                        "outcome": restoreExpansionOutcome,
                        "duration": restoreExpansionStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        let normalizedPaths = paths.map { normalizeUserInputPath($0) }.filter { !$0.isEmpty }
        var targetFullPaths = Set<String>()

        for path in normalizedPaths {
            let standardized = (path as NSString).standardizingPath
            if path.hasPrefix("/") {
                if fileHierarchyIndex.foldersByFullPath[standardized] != nil {
                    targetFullPaths.insert(standardized)
                }
            } else if let folder = findFolderByRelativePath(standardized) {
                targetFullPaths.insert(folder.standardizedFullPath)
            }
        }

        let currentExpanded = Set(expandedFolderPaths.map { ($0 as NSString).standardizingPath })
        let toCollapse = currentExpanded.subtracting(targetFullPaths)
        let toExpand = targetFullPaths.subtracting(currentExpanded)
        #if DEBUG
            restoreExpansionTargetFolders = targetFullPaths.count
            restoreExpansionCollapseCount = toCollapse.count
            restoreExpansionExpandCount = toExpand.count
        #endif
        guard !toCollapse.isEmpty || !toExpand.isEmpty else {
            #if DEBUG
                restoreExpansionOutcome = "noChange"
            #endif
            return
        }

        let chunkSize = 500
        let foldersByFullPath = fileHierarchyIndex.foldersByFullPath

        isApplyingExpansionState = true
        defer { isApplyingExpansionState = false }

        var didChange = false
        let collapseList = Array(toCollapse)
        if !collapseList.isEmpty {
            var index = 0
            while index < collapseList.count {
                guard !Task.isCancelled else {
                    #if DEBUG
                        restoreExpansionOutcome = "cancelled"
                    #endif
                    return
                }
                let end = min(index + chunkSize, collapseList.count)
                for path in collapseList[index ..< end] {
                    if let folder = foldersByFullPath[path], folder.isExpanded {
                        folder.setExpanded(false)
                        didChange = true
                    }
                }
                index = end
                await Task.yield()
            }
        }

        let expandList = Array(toExpand)
        if !expandList.isEmpty {
            var index = 0
            while index < expandList.count {
                guard !Task.isCancelled else {
                    #if DEBUG
                        restoreExpansionOutcome = "cancelled"
                    #endif
                    return
                }
                let end = min(index + chunkSize, expandList.count)
                for path in expandList[index ..< end] {
                    if let folder = foldersByFullPath[path] {
                        if expandParentChain(of: folder) {
                            didChange = true
                        }
                    }
                }
                index = end
                await Task.yield()
            }
        }

        #if DEBUG
            restoreExpansionDidChange = didChange
        #endif
        if didChange {
            workspaceManager?.markWorkspaceDirty()
        }
    }

    /// Helper method to ensure all parent folders are expanded
    func expandParentChain(of folder: FolderViewModel) -> Bool {
        var didChange = false
        var current: FolderViewModel? = folder
        var seen = Set<UUID>()
        while let parentFolder = current, seen.insert(parentFolder.id).inserted {
            if !parentFolder.isExpanded {
                parentFolder.setExpanded(true)
                didChange = true
            }
            current = parentFolder.parent
        }
        return didChange
    }

    /// Attaches a lightweight root shell for an already-loaded store root without materializing descendants.
    /// The shell identity tracks `WorkspaceRootRecord.id`; persisted UI state remains keyed by
    /// workspace/path/kind through `rootShellPersistenceKeysByRootKey` and existing path-based state.
    @MainActor
    @discardableResult
    func attachRootShell(for rootRecord: WorkspaceRootRecord, workspaceID: UUID?) throws -> FolderViewModel {
        try attachRootShellInternal(for: rootRecord, workspaceID: workspaceID, notifyRootChange: true).folder
    }

    @MainActor
    private func attachRootShellInternal(
        for rootRecord: WorkspaceRootRecord,
        workspaceID: UUID?,
        notifyRootChange: Bool
    ) throws -> RootShellAttachment {
        let rootKey = rootKey(forPath: rootRecord.standardizedFullPath)
        if let existing = rootFolders.first(where: { $0.standardizedFullPath == rootKey }) {
            guard existing.id == rootRecord.id else {
                throw WorkspaceRootShellError.conflictingRootShell(
                    path: rootKey,
                    existingID: existing.id,
                    incomingID: rootRecord.id
                )
            }
            workspaceFileContextRootsByRootKey[rootKey] = rootRecord
            commitRootShellPersistenceKey(rootRecord: rootRecord, workspaceID: workspaceID, rootKey: rootKey)
            if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == rootRecord.id {
                preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
            }
            rootShellLoadedPaths.insert(rootKey)
            fileHierarchyIndex.insertFolder(existing, rootKey: rootKey)
            registerExpansionTracking(for: existing)
            invalidateStaticSnapshot(forRootFullPath: rootKey)
            return RootShellAttachment(folder: existing, didAppend: false)
        }

        let rootFolder = Folder(
            id: rootRecord.id,
            name: rootRecord.name,
            path: rootRecord.fullPath,
            modificationDate: Date()
        )
        let sortOverride: SortMethod? = rootRecord.kind == .workspaceGitData ? .dateNewest : nil
        let rootFolderVM = FolderViewModel(
            folder: rootFolder,
            rootPath: rootRecord.fullPath,
            isExpanded: true,
            sortMethod: currentSortMethod,
            sortMethodOverride: sortOverride,
            isSystemRoot: rootRecord.isSystemRoot
        )

        appendRootFolder(rootFolderVM)
        workspaceFileContextRootsByRootKey[rootKey] = rootRecord
        commitRootShellPersistenceKey(rootRecord: rootRecord, workspaceID: workspaceID, rootKey: rootKey)
        if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == rootRecord.id {
            preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        }
        rootShellLoadedPaths.insert(rootKey)
        fileHierarchyIndex.insertFolder(rootFolderVM, rootKey: rootKey)
        registerExpansionTracking(for: rootFolderVM)
        invalidateStaticSnapshot(forRootFullPath: rootKey)
        if let workspaceID {
            setCurrentWorkspaceID(workspaceID)
        }
        if notifyRootChange {
            publishRootShellProjectionsChanged()
        }
        return RootShellAttachment(folder: rootFolderVM, didAppend: true)
    }

    @MainActor
    private func commitRootShellPersistenceKey(
        rootRecord: WorkspaceRootRecord,
        workspaceID: UUID?,
        rootKey: RootKey
    ) {
        rootShellPersistenceKeysByRootKey[rootKey] = WorkspaceRootShellPersistenceKey(
            workspaceID: workspaceID,
            standardizedRootPath: rootKey,
            kind: rootRecord.kind
        )
    }

    @MainActor
    func ownsActiveVisibleRootShell(rootID: UUID) -> Bool {
        workspaceFileContextRootsByRootKey.values.contains { $0.id == rootID }
            || preloadedWorkspaceFileContextRootsByRootKey.values.contains { $0.id == rootID }
    }

    @MainActor
    func detachRootPresentationsIfUnowned(ids rootIDs: [UUID]) async {
        let unownedIDs = rootIDs.filter { !ownsActiveVisibleRootShell(rootID: $0) }
        guard !unownedIDs.isEmpty else { return }
        await unloadPresentationRoots(unownedIDs, preservingRetentions: true)
    }

    @MainActor
    func settleRootPresentation(
        _ presentation: WorkspaceFileContextStore.RootPresentationHandoff,
        attached: Bool,
        mayDetach: Bool = true
    ) async {
        let isCurrentStore = workspaceFileContextStore === presentation.store
        await presentation.store.settleRootPresentation(
            presentation,
            attached: attached && isCurrentStore,
            detachIfUnowned: !isCurrentStore || (mayDetach && !ownsActiveVisibleRootShell(rootID: presentation.root.id)),
            viewportID: runtimeViewportID
        )
    }

    /// Detaches only the root shell/projection state. Store unloading is optional so later workspace
    /// switch code can separate UI shell lifecycle from catalog ownership.
    @MainActor
    @discardableResult
    func detachRootShell(forRootPath path: String, unloadStoreRoot: Bool = true) async -> Bool {
        let rootKey = rootKey(forPath: path)
        guard let folder = rootFolders.first(where: { $0.standardizedFullPath == rootKey }) else { return false }
        let detachedRoot = detachRootShellReferences(folder)
        if unloadStoreRoot {
            invalidateRootLoadToken(forRootKey: rootKey)
            _ = advanceRootReplayIngressGeneration(forRootKey: rootKey)
            await deferredReplay.unregisterActiveRootGeneration(forRootKey: rootKey)
            if let detachedRoot {
                await unloadPresentationRoots([detachedRoot.id])
            }
        }
        return true
    }

    @MainActor
    func detachRootShellReferences(_ folder: FolderViewModel) -> WorkspaceRootRecord? {
        let stdRoot = folder.standardizedFullPath
        let rootKey = rootKey(forPath: folder.fullPath)
        appliedIndexProjectionHandledGenerationByRootID.removeValue(forKey: folder.id)
        unregisterExpansionTracking(for: folder)
        dropSelections(underFolderFullPath: folder.fullPath)
        normalizeSelectionState()
        removeRootFolderReferences(folder)
        removeRootFolders { $0.id == folder.id }
        rootShellLoadedPaths.remove(stdRoot)
        rootShellLoadedPaths.remove(rootKey)
        rootShellPersistenceKeysByRootKey.removeValue(forKey: rootKey)
        let detachedRoot: WorkspaceRootRecord? = if workspaceFileContextRootsByRootKey[rootKey]?.id == folder.id {
            workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        } else {
            nil
        }
        if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == folder.id {
            preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
        }
        invalidateStaticSnapshot(forRootFullPath: stdRoot)
        removeHierarchyGenerationEntry(forRootFullPath: stdRoot)
        publishRootShellProjectionsChanged()
        if rootFolders.isEmpty {
            allFoldersUnloadedPublisher.send(())
        }
        return detachedRoot
    }

    @MainActor
    private func resetRootShellToUnmaterializedProjection(_ folder: FolderViewModel) {
        let rootKey = rootKey(forPath: folder.fullPath)
        unregisterExpansionTracking(for: folder)
        removeRootFolderReferences(folder)
        folder.setChildren([])
        fileHierarchyIndex.insertFolder(folder, rootKey: rootKey)
        registerExpansionTracking(for: folder)
        invalidateStaticSnapshot(forRootFullPath: folder.standardizedFullPath)
        publishRootShellProjectionsChanged()
    }

    /// When refreshRootFolderStateAfterLoad is false, the caller must perform a later
    /// refreshRootFolderState() after any restored selection state has been applied.
    @MainActor
    func loadFolder(
        at url: URL,
        for workspace: WorkspaceModel,
        freshStart: Bool = false,
        rootKind: RootKind = .user,
        refreshRootFolderStateAfterLoad: Bool = true
    ) async throws {
        // Use stable string key for root/service mirrors (avoids URL key instability)
        let rootKey = rootKey(forPath: url.path)
        #if DEBUG
            let loadFolderTotalStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let restorePerfRootKind = restorePerfRootKindName(rootKind)
            let restorePerfRootName = url.lastPathComponent
        #endif

        if freshStart {
            await unloadAllRootFolders()
        }

        workspaceFilesDebugLog("Loading folder root shell (async): \(url.path)")
        setIsLoading(true)

        // A same-key identity-pinned teardown owns this path until its Store unload settles.
        // No suspension separates this wait from the shell check and the load-token claim below.
        let lifecycleBeforeTeardownWait = rootLoadLifecycleGeneration
        while let teardown = rootTeardownsByRootKey[rootKey] {
            _ = await teardown.task.value
        }
        // A workspace unload during the wait obsoletes this load, as it would a claimed token.
        guard rootLoadLifecycleGeneration == lifecycleBeforeTeardownWait else {
            setIsLoading(false)
            throw CancellationError()
        }

        let hadRootShellBeforeLoad = isFolderAlreadyLoaded(url)
        if hadRootShellBeforeLoad {
            workspaceFilesDebugLog("Root shell already loaded: \(url.path)")
            setIsLoading(false)
            #if DEBUG
                restorePerfRecorder.event(
                    "folderLoad.total",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootKind": restorePerfRootKind,
                        "rootName": restorePerfRootName,
                        "outcome": "alreadyLoaded",
                        "duration": loadFolderTotalStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        let loadToken = beginRootLoadToken(forRootKey: rootKey)
        activeRootLoadCountByRootKey[rootKey, default: 0] += 1
        defer {
            if let count = activeRootLoadCountByRootKey[rootKey], count > 1 {
                activeRootLoadCountByRootKey[rootKey] = count - 1
            } else {
                activeRootLoadCountByRootKey.removeValue(forKey: rootKey)
            }
        }
        let loadTaskID = UUID()
        let loadRootPath = url.path
        currentFolderLoadingTaskID = loadTaskID

        let loadTask = Task {
            let rootPath = url.path
            let stdRootPath = (rootPath as NSString).standardizingPath
            var pendingPresentation: WorkspaceFileContextStore.RootPresentationHandoff?
            var appendedRootFolder: FolderViewModel?
            var attachedRootFolder: FolderViewModel?
            do {
                try validateRootLoadToken(loadToken)
                setCurrentWorkspaceID(workspace.id)
                await deferredReplay.clearRoot(rootKey)
                try validateRootLoadToken(loadToken)

                #if DEBUG
                    let storeLoadStartMS = restorePerfRecorder.timestampMSIfEnabled()
                #endif
                let presentation = try await workspaceFileContextStore.loadRootForPresentation(
                    path: rootPath,
                    isSystemRoot: rootKind == .supplementalSystem,
                    kind: workspaceRootKind(for: rootKind, url: url),
                    respectRepoIgnore: self.respectRepoIgnore,
                    respectCursorignore: self.respectCursorignore,
                    skipSymlinks: self.skipSymlinks,
                    enableHierarchicalIgnores: self.enableHierarchicalIgnores,
                    cancellationOwnerID: loadTaskID
                )
                pendingPresentation = presentation
                let workspaceRootRecord = presentation.root
                #if DEBUG
                    restorePerfRecorder.event(
                        "folderLoad.storeLoad",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "rootKind": restorePerfRootKind,
                            "rootName": restorePerfRootName,
                            "rootID": restorePerfRecorder.shortID(workspaceRootRecord.id),
                            "wasPreloadedCandidate": "\(preloadedWorkspaceFileContextRootsByRootKey[rootKey] != nil)",
                            "outcome": "success",
                            "duration": storeLoadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                try validateRootLoadToken(loadToken)

                #if DEBUG
                    let rootVMInitStartMS = restorePerfRecorder.timestampMSIfEnabled()
                #endif
                let rootShellAttachment: RootShellAttachment
                do {
                    beginRootShellProjectionChangeBatch()
                    defer { endRootShellProjectionChangeBatch() }
                    rootShellAttachment = try attachRootShellInternal(
                        for: workspaceRootRecord,
                        workspaceID: workspace.id,
                        notifyRootChange: true
                    )
                    try validateRootLoadToken(loadToken)
                    if rootKind == .user {
                        reorderRootFolders(to: workspace.repoPaths)
                    }
                }
                let rootFolderVM = rootShellAttachment.folder
                attachedRootFolder = rootFolderVM
                if rootShellAttachment.didAppend {
                    folderBeingAdded = rootFolderVM
                    appendedRootFolder = rootFolderVM
                }
                #if DEBUG
                    restorePerfRecorder.event(
                        "folderLoad.rootShellAttach",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "rootKind": restorePerfRootKind,
                            "rootName": restorePerfRootName,
                            "duration": rootVMInitStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                    if let rootLoadDidAttachRootShellHandler {
                        await rootLoadDidAttachRootShellHandler(stdRootPath, workspaceRootRecord.id)
                    }
                #endif
                try validateRootLoadToken(loadToken)
                rootShellLoadedPaths.insert(stdRootPath)
                invalidateStaticSnapshot(forRootFullPath: rootFolderVM.standardizedFullPath)

                try await performPostCatalogRootWork(
                    for: workspaceRootRecord,
                    workspace: workspace,
                    rootKind: rootKind
                )
                try validateRootLoadToken(loadToken)

                if refreshRootFolderStateAfterLoad {
                    refreshRootFolderState()
                }

                setIsLoading(false)
                folderBeingAdded = nil
                folderDidFinishLoadingPublisher.send(rootFolderVM)
                await settleRootPresentation(presentation, attached: true)
                #if DEBUG
                    restorePerfRecorder.event(
                        "folderLoad.total",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "rootKind": restorePerfRootKind,
                            "rootName": restorePerfRootName,
                            "outcome": "success",
                            "duration": loadFolderTotalStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
            } catch {
                let tokenIsCurrent = isRootLoadTokenCurrent(loadToken)
                let loadedRootIsCurrent = pendingPresentation.map {
                    workspaceFileContextRootsByRootKey[rootKey]?.id == $0.root.id
                } ?? false
                let shouldRetainLoadedRoot = error is FileSystemWatcherActivationError
                    && tokenIsCurrent
                    && loadedRootIsCurrent
                    && attachedRootFolder != nil
                if shouldRetainLoadedRoot, let attachedRootFolder {
                    if refreshRootFolderStateAfterLoad {
                        refreshRootFolderState()
                    }
                    setIsLoading(false)
                    folderBeingAdded = nil
                    folderDidFinishLoadingPublisher.send(attachedRootFolder)
                    #if DEBUG
                        restorePerfRecorder.event(
                            "folderLoad.total",
                            fields: [
                                "workspaceID": restorePerfRecorder.shortID(workspace.id),
                                "rootKind": restorePerfRootKind,
                                "rootName": restorePerfRootName,
                                "outcome": "watcherErrorRetained",
                                "duration": loadFolderTotalStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                            ]
                        )
                    #endif
                    print("Loaded folder without active watcher: \(error)")
                    setError(.failedToLoadFolder(error))
                    if let pendingPresentation {
                        await settleRootPresentation(pendingPresentation, attached: true)
                    }
                    throw error
                }

                let lifecycleIsCurrent = rootLoadLifecycleGeneration == loadToken.lifecycleGeneration
                let currentRootGeneration = rootLoadGenerationByRootKey[rootKey]
                let hasNewerRootLoadForKey = if lifecycleIsCurrent {
                    currentRootGeneration != nil && currentRootGeneration != loadToken.rootGeneration
                } else {
                    currentRootGeneration != nil
                }
                let hasNewerShellInNewerLifecycle = !lifecycleIsCurrent
                    && workspaceFileContextRootsByRootKey[rootKey] != nil
                let canCleanSharedRootState = tokenIsCurrent
                    || (!hasNewerRootLoadForKey && !hasNewerShellInNewerLifecycle)
                let loadOwnsRootShell = appendedRootFolder != nil || !hadRootShellBeforeLoad
                if canCleanSharedRootState {
                    await workspaceFileContextStore.cancelRootLoad(path: rootPath, ownerID: loadTaskID)
                }
                let lifecycleStillMatchesAfterCancel = rootLoadLifecycleGeneration == loadToken.lifecycleGeneration
                if let pendingPresentation {
                    let rootID = pendingPresentation.root.id
                    if canCleanSharedRootState, loadOwnsRootShell {
                        if lifecycleStillMatchesAfterCancel,
                           workspaceFileContextRootsByRootKey[rootKey]?.id == rootID
                        {
                            workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
                            rootShellPersistenceKeysByRootKey.removeValue(forKey: rootKey)
                        }
                        if lifecycleStillMatchesAfterCancel,
                           preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == rootID
                        {
                            preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
                        }
                    }
                    await settleRootPresentation(
                        pendingPresentation,
                        attached: false,
                        mayDetach: canCleanSharedRootState && loadOwnsRootShell
                    )
                } else if canCleanSharedRootState,
                          loadOwnsRootShell,
                          lifecycleStillMatchesAfterCancel,
                          let workspaceRoot = workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
                {
                    rootShellPersistenceKeysByRootKey.removeValue(forKey: rootKey)
                    await detachRootPresentationsIfUnowned(ids: [workspaceRoot.id])
                }
                let canCleanShellState = canCleanSharedRootState
                    && (lifecycleStillMatchesAfterCancel || workspaceFileContextRootsByRootKey[rootKey] == nil)
                if canCleanShellState {
                    await deferredReplay.unregisterActiveRootGeneration(forRootKey: rootKey)
                    self.currentSlicesByRoot.removeValue(forKey: stdRootPath)
                    self.requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
                }

                if let appendedRootFolder {
                    removePartiallyLoadedRoot(
                        appendedRootFolder,
                        notifyWorkspaceManager: false,
                        cleanupSharedRootState: canCleanShellState
                    )
                } else if let attachedRootFolder, !loadOwnsRootShell {
                    resetRootShellToUnmaterializedProjection(attachedRootFolder)
                } else if canCleanShellState {
                    removeFolderBeingAdded()
                }

                #if DEBUG
                    restorePerfRecorder.event(
                        "folderLoad.total",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "rootKind": restorePerfRootKind,
                            "rootName": restorePerfRootName,
                            "outcome": error is CancellationError ? "cancelled" : "error",
                            "duration": loadFolderTotalStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                if error is CancellationError {
                    print("Load folder cancelled for: \(url.path)")
                } else {
                    print("Failed to load folder: \(error)")
                    setError(.failedToLoadFolder(error))
                }
                setIsLoading(false)
                throw error
            }
        }
        currentFolderLoadingTask = loadTask

        defer {
            if currentFolderLoadingTaskID == loadTaskID {
                currentFolderLoadingTask = nil
                currentFolderLoadingTaskID = nil
            }
        }
        try await withTaskCancellationHandler {
            try await loadTask.value
        } onCancel: {
            Task { @MainActor in
                guard self.isRootLoadTokenCurrent(loadToken) else { return }
                loadTask.cancel()
                if self.currentFolderLoadingTaskID == loadTaskID {
                    self.currentFolderLoadingTask?.cancel()
                }
                await self.workspaceFileContextStore.cancelRootLoad(path: loadRootPath, ownerID: loadTaskID)
            }
        }
    }

    @MainActor
    func performPostCatalogRootWork(
        for rootRecord: WorkspaceRootRecord,
        workspace: WorkspaceModel,
        rootKind: RootKind
    ) async throws {
        let rootKey = rootKey(forPath: rootRecord.standardizedFullPath)
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == rootRecord.id else { return }
        setCurrentWorkspaceID(workspace.id)

        let rootReplayIngressGeneration = advanceRootReplayIngressGeneration(forRootKey: rootKey)
        await deferredReplay.registerActiveRootGeneration(rootReplayIngressGeneration, forRootKey: rootKey)
        // A watcher activation failure must still be surfaced to the caller, but it must not
        // skip persisted selection-slice hydration for an otherwise loaded root, so the throw is
        // deferred until the remaining post-catalog work completes.
        var deferredWatcherStartError: Error?
        do {
            try await workspaceFileContextStore.startWatchingRoot(id: rootRecord.id)
        } catch {
            if error is CancellationError { throw error }
            deferredWatcherStartError = error
        }
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == rootRecord.id else { return }

        let partitionData = await selectionSliceCoordinator.loadSlices(
            forRootPath: rootRecord.standardizedFullPath,
            scope: PartitionScope(workspaceID: workspace.id, tabID: currentTabID)
        )
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == rootRecord.id else { return }
        if partitionData.isEmpty {
            currentSlicesByRoot.removeValue(forKey: rootRecord.standardizedFullPath)
        } else {
            currentSlicesByRoot[rootRecord.standardizedFullPath] = partitionData
        }
        requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")

        if let deferredWatcherStartError {
            throw deferredWatcherStartError
        }
    }

    @MainActor
    func registerPreloadedWorkspaceRoot(_ root: WorkspaceRootRecord) {
        let rootKey = root.standardizedFullPath
        guard workspaceFileContextRootsByRootKey[rootKey]?.id != root.id else { return }
        preloadedWorkspaceFileContextRootsByRootKey[rootKey] = root
    }

    @MainActor
    func unloadUncommittedPreloadedWorkspaceRoots() async {
        let roots = Array(preloadedWorkspaceFileContextRootsByRootKey.values)
        preloadedWorkspaceFileContextRootsByRootKey.removeAll()
        await unloadPresentationRoots(roots.map(\.id))
    }

    @MainActor
    func loadSupplementalRoot(
        at url: URL,
        for workspace: WorkspaceModel,
        refreshRootFolderStateAfterLoad: Bool = true
    ) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
        try await loadFolder(
            at: url,
            for: workspace,
            freshStart: false,
            rootKind: .supplementalSystem,
            refreshRootFolderStateAfterLoad: refreshRootFolderStateAfterLoad
        )
    }

    @MainActor
    func ensureGitDataRootLoaded(
        workspace: WorkspaceModel,
        workspaceManager: WorkspaceManagerViewModel,
        refreshRootFolderStateAfterLoad: Bool = true
    ) async throws -> WorkspaceRootRef {
        guard workspace.isSystemWorkspace == false else {
            throw GitDataRootLoadError.systemWorkspace(workspaceID: workspace.id)
        }

        let gitDataURL = workspaceManager.gitDataDirectory(for: workspace)
        if !isFolderAlreadyLoaded(gitDataURL) {
            try await loadSupplementalRoot(
                at: gitDataURL,
                for: workspace,
                refreshRootFolderStateAfterLoad: refreshRootFolderStateAfterLoad
            )
        }

        guard let exactRoot = await workspaceFileContextStore.exactRootRef(
            path: gitDataURL.path,
            kind: .workspaceGitData
        ) else {
            throw GitDataRootLoadError.exactRootUnavailable(path: gitDataURL.path)
        }
        return exactRoot
    }

    func removeFolderBeingAdded() {
        if let folder = folderBeingAdded {
            removePartiallyLoadedRoot(folder, notifyWorkspaceManager: true)
        }
    }

    private func removePartiallyLoadedRoot(
        _ folder: FolderViewModel,
        notifyWorkspaceManager: Bool,
        cleanupSharedRootState: Bool = true
    ) {
        let stdPath = folder.standardizedFullPath
        if cleanupSharedRootState {}
        unregisterExpansionTracking(for: folder)
        if cleanupSharedRootState {
            removeRootFolderReferences(folder)
        }
        // Remove only this captured partial VM. A newer same-path load can reuse the
        // stable store root ID, so ID-based removal can detach the new owner.
        let rootCountBeforeRemoval = rootFolders.count
        removeRootFolders { $0 === folder }
        let removedRootFolder = rootFolders.count != rootCountBeforeRemoval
        if let currentFolderBeingAdded = folderBeingAdded, currentFolderBeingAdded === folder {
            folderBeingAdded = nil
        }
        if notifyWorkspaceManager {
            // Notify WorkspaceManager so it drops the path from the workspace model
            // and persists the change. This prevents a user-cancelled folder from
            // re-appearing on next launch / save.
            let folderPath = folder.fullPath
            let manager = workspaceManager
            Task { [weak manager] in
                await manager?.removeActiveWorkspaceRoot(path: folderPath)
            }
        }

        if cleanupSharedRootState {
            // Remove the root from the absolute-path index to avoid stale entries
            fileHierarchyIndex.removeFolder(forKey: stdPath, expectedRootKey: stdPath)
            let rootKey = rootKey(forPath: folder.fullPath)
            rootShellPersistenceKeysByRootKey.removeValue(forKey: rootKey)
            if workspaceFileContextRootsByRootKey[rootKey]?.id == folder.id {
                workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
            }
            if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == folder.id {
                preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
            }
            rootShellLoadedPaths.remove(stdPath)

            // Clean up per-root generation entry and invalidate snapshot
            removeHierarchyGenerationEntry(forRootFullPath: stdPath)
        }
        invalidateStaticSnapshot(forRootFullPath: nil)
        if removedRootFolder {
            publishRootShellProjectionsChanged()
        }
    }

    func unloadRootFolder(for url: URL) async {
        let standardizedPath = (url.path as NSString).standardizingPath
        guard let folder = rootFolders.first(where: { $0.standardizedFullPath == standardizedPath }) else {
            return
        }
        await unloadRootFolder(folder)
    }

    /*
     @MainActor
     public func fullRefresh() async {
         setError(nil)
         let rootURLs = self.rootFolders.map { URL(fileURLWithPath: $0.fullPath) }

         for url in rootURLs {
             await self.unloadRootFolder(for: url)
         }

         for url in rootURLs {
             try? await self.loadFolder(at: url, for: nil, freshStart: false)
         }

         //self.refreshRootFolderState()
         self.onRootFoldersChanged?()
     }
     */

    func requestRefresh() {
        onRequestRefresh?()
    }

    @MainActor
    func requestFileSystemSettingsRefresh() {
        forceReloadOnNextFileSystemSettingsRefresh = true
        requestRefresh()
    }

    @discardableResult
    func refreshContents(model: WorkspaceModel, forceRefresh: Bool = false) async -> Bool {
        setError(nil)
        var didStructurallyRefreshRoots = false

        let forceReloadForSettings = forceReloadOnNextFileSystemSettingsRefresh
        forceReloadOnNextFileSystemSettingsRefresh = false

        // Iterate in deterministic order: user roots (in rootFolders order) then system roots
        // This prevents non-deterministic ordering from dictionary iteration
        let orderedRoots = rootFolders.filter { !$0.isSystemRoot } + rootFolders.filter(\.isSystemRoot)

        for rootFolder in orderedRoots {
            let rootKey = rootKey(forPath: rootFolder.fullPath)
            let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey]

            do {
                let shouldForceReload = forceRefresh || forceReloadForSettings
                if shouldForceReload {
                    didStructurallyRefreshRoots = true
                    let rootKind: RootKind = rootFolder.isSystemRoot ? .supplementalSystem : .user
                    let rootURL = URL(fileURLWithPath: rootFolder.fullPath)
                    await unloadRootFolder(for: rootURL)
                    try await loadFolder(at: rootURL, for: model, freshStart: false, rootKind: rootKind)
                    continue
                }

                var ignoreRulesChanged = false
                if let workspaceRoot {
                    let storeIgnoreRulesChanged = try await workspaceFileContextStore.refreshFileSystemSettings(
                        rootID: workspaceRoot.id,
                        respectRepoIgnore: respectRepoIgnore,
                        respectCursorignore: respectCursorignore,
                        skipSymlinks: skipSymlinks,
                        enableHierarchicalIgnores: enableHierarchicalIgnores
                    )
                    ignoreRulesChanged = ignoreRulesChanged || storeIgnoreRulesChanged
                }

                if ignoreRulesChanged {
                    didStructurallyRefreshRoots = true
                    let rootKind: RootKind = rootFolder.isSystemRoot ? .supplementalSystem : .user
                    let rootURL = URL(fileURLWithPath: rootFolder.fullPath)
                    await unloadRootFolder(for: rootURL)
                    try await loadFolder(at: rootURL, for: model, freshStart: false, rootKind: rootKind)
                }
            } catch {
                print("Error updating workspace file-system settings: \(error)")
            }
        }

        // Keep UI and internal order in sync with the workspace config.
        let didReorderRoots = reorderRootFolders(to: model.repoPaths)

        // If this refresh genuinely unloaded/reloaded roots, emit one final broad
        // invalidation after the in-place work settles. Pure soft refreshes and
        if didStructurallyRefreshRoots && !didReorderRoots {
            publishRootShellProjectionsChanged()
        }
        return didStructurallyRefreshRoots || didReorderRoots
    }

    // ------------------------------------------------------------------
    // MARK: Mention support

    /// ------------------------------------------------------------------
    /// Toggles selection for a file or *entire* folder by relative path.
    /// Called by the "@-mention" text editor when a token is committed.
    @MainActor
    func togglePath(_ relativePath: String) {
        if let file = findFileByRelativePath(relativePath) {
            toggleFile(file, fromSearch: true)
            refreshRootFolderState()
            return
        }
        if let folder = findFolderByRelativePath(relativePath) {
            folder.forceCheckRecursive()
            refreshRootFolderState()
        }
    }

    // ------------------------------------------------------------------
    // MARK: Explicit helpers for mention tokens (add / remove)

    /// ------------------------------------------------------------------
    /// Ensures the given path is **selected/checked**.
    /// If it is already selected nothing happens.
    @MainActor
    func selectPath(_ relativePath: String, kind: MentionKind?) {
        let normalizedPath = normalizeUserInputPath(relativePath)
        let standardizedPath = (normalizedPath as NSString).standardizingPath
        let isAbsolute = standardizedPath.hasPrefix("/")

        // Resolve candidate VMs depending on path kind
        let fileVM: FileViewModel? = isAbsolute
            ? findFileByFullPath(standardizedPath)
            : findFileByRelativePath(standardizedPath)
        let folderVM: FolderViewModel? = isAbsolute
            ? findFolderByFullPath(standardizedPath)
            : findFolderByRelativePath(standardizedPath)

        // 1️⃣ Explicit kind supplied ------------------------------------------------
        if let kind {
            switch kind {
            case .folder:
                if let folder = folderVM, folder.checkboxState != .checked {
                    folder.forceCheckRecursive()
                    refreshRootFolderState()
                }
                return
            case .file:
                if let file = fileVM, !file.isChecked {
                    setFileToggled(file, isToggled: true)
                    refreshRootFolderState()
                }
                return
            case .skill:
                return
            }
        }

        // 2️⃣ Kind not supplied – best-effort inference -----------------------------
        if let file = fileVM, !file.isChecked {
            setFileToggled(file, isToggled: true)
            refreshRootFolderState()
        } else if let folder = folderVM, folder.checkboxState != .checked {
            folder.forceCheckRecursive()
            refreshRootFolderState()
        }
    }

    /// Removes the selection for the given path when it is currently selected.
    @MainActor
    func deselectPath(_ relativePath: String, kind: MentionKind?) {
        let normalizedPath = normalizeUserInputPath(relativePath)
        let standardizedPath = (normalizedPath as NSString).standardizingPath
        let isAbsolute = standardizedPath.hasPrefix("/")

        let fileVM: FileViewModel? = isAbsolute
            ? findFileByFullPath(standardizedPath)
            : findFileByRelativePath(standardizedPath)
        let folderVM: FolderViewModel? = isAbsolute
            ? findFolderByFullPath(standardizedPath)
            : findFolderByRelativePath(standardizedPath)

        // 1️⃣ Explicit kind supplied ------------------------------------------------
        if let kind {
            switch kind {
            case .folder:
                if let folder = folderVM, folder.checkboxState != .unchecked {
                    setFolderStateOnSubtree(folder, newState: .unchecked)
                    refreshRootFolderState()
                }
                return
            case .file:
                if let file = fileVM, file.isChecked {
                    setFileToggled(file, isToggled: false)
                    refreshRootFolderState()
                }
                return
            case .skill:
                return
            }
        }

        // 2️⃣ Kind not supplied – inference ----------------------------------------
        if let file = fileVM, file.isChecked {
            setFileToggled(file, isToggled: false)
            refreshRootFolderState()
        } else if let folder = folderVM, folder.checkboxState != .unchecked {
            setFolderStateOnSubtree(folder, newState: .unchecked)
            refreshRootFolderState()
        }
    }

    /// Rebuilds the UI projection index *only* for the given root folder: removes old references,
    /// then re-walks the already-materialized UI tree to add fresh entries.
    ///
    /// This is not a canonical workspace index rebuild; `WorkspaceFileContextStore` owns that.
    /// Keep calls exceptional: root load/unload, store applied-index recovery/resync, or local
    /// UI projection repair after incremental child identity-preserving updates.
    @MainActor
    func rebuildFileHierarchyIndex(for rootFolder: FolderViewModel) {
        let signpost = RepoFileReplayPerf.begin("rebuildFileHierarchyIndex")
        defer { RepoFileReplayPerf.end("rebuildFileHierarchyIndex", signpost) }
        let rootKey = rootFolder.standardizedFullPath
        #if DEBUG
            let totalStartMS = debugPerfTimestampMS()
            let totalFolderKeysBefore = fileHierarchyIndex.foldersByFullPath.count
            let totalFileKeysBefore = fileHierarchyIndex.filesByFullPath.count
            let ownedFolderKeysBefore = fileHierarchyIndex.folderPathsByRoot[rootKey]?.count ?? 0
            let ownedFileKeysBefore = fileHierarchyIndex.filePathsByRoot[rootKey]?.count ?? 0

            let candidateStartMS = debugPerfTimestampMS()
        #endif
        let cleanup = rootReferenceCleanupPlan(for: rootFolder)
        #if DEBUG
            let cleanupCandidateSelectionDurationMS = debugPerfElapsedMS(since: candidateStartMS)
            let fileRemovalStartMS = debugPerfTimestampMS()
        #endif
        #if DEBUG
            let cleanupFileRemovalDurationMS = debugPerfElapsedMS(since: fileRemovalStartMS)

            let folderRemovalStartMS = debugPerfTimestampMS()
        #endif
        fileHierarchyIndex.removeOwnedEntries(
            forRootKey: cleanup.rootKey,
            folderPaths: cleanup.folderPaths,
            filePaths: cleanup.filePaths
        )
        #if DEBUG
            let cleanupFolderRemovalDurationMS = debugPerfElapsedMS(since: folderRemovalStartMS)
            let traversalStartMS = debugPerfTimestampMS()
        #endif
        // Compute the owner key the insertion overload used to derive for each node.
        let standardizedOwnerRootKey = StandardizedPath.absolute(rootKey)
        #if DEBUG
            var stats = ReindexTraversalStats()
            reindexFolderRecursively(rootFolder, into: &fileHierarchyIndex, standardizedOwnerRootKey: standardizedOwnerRootKey, stats: &stats)
            let reindexTraversalDurationMS = debugPerfElapsedMS(since: traversalStartMS)

            let totalDurationMS = debugPerfElapsedMS(since: totalStartMS)
            appliedIndexProjectionIndexRebuildCount += 1
            appliedIndexProjectionIndexRebuildTotalDurationMS += totalDurationMS
            appliedIndexProjectionIndexRebuildTraversalDurationMS += reindexTraversalDurationMS
            appliedIndexProjectionIndexRebuildVisitedFolderCount += stats.visitedFolderCount
            appliedIndexProjectionIndexRebuildVisitedFileCount += stats.visitedFileCount
            lastIndexRebuildPerfSample = IndexRebuildPerfSample(
                rootKey: rootKey,
                totalFolderKeysBefore: totalFolderKeysBefore,
                totalFileKeysBefore: totalFileKeysBefore,
                ownedFolderKeysBefore: ownedFolderKeysBefore,
                ownedFileKeysBefore: ownedFileKeysBefore,
                cleanupCandidateFolderKeys: cleanup.folderPaths.count,
                cleanupCandidateFileKeys: cleanup.filePaths.count,
                usedOwnershipFallback: cleanup.usedFallbackGlobalScan,
                cleanupCandidateSelectionDurationMS: cleanupCandidateSelectionDurationMS,
                cleanupFolderRemovalDurationMS: cleanupFolderRemovalDurationMS,
                cleanupFileRemovalDurationMS: cleanupFileRemovalDurationMS,
                reindexTraversalDurationMS: reindexTraversalDurationMS,
                reindexVisitedFolderCount: stats.visitedFolderCount,
                reindexVisitedFileCount: stats.visitedFileCount,
                totalDurationMS: totalDurationMS
            )
        #else
            reindexFolderRecursively(rootFolder, into: &fileHierarchyIndex, standardizedOwnerRootKey: standardizedOwnerRootKey)
        #endif
    }

    #if DEBUG
        struct ReindexTraversalStats {
            var visitedFolderCount: Int = 0
            var visitedFileCount: Int = 0
        }

        /// Recursively inserts folder/files into 'fileHierarchyIndex'.
        @MainActor
        private func reindexFolderRecursively(
            _ folder: FolderViewModel,
            into index: inout FileHierarchyIndex,
            standardizedOwnerRootKey: String,
            stats: inout ReindexTraversalStats
        ) {
            var visitedFolderIDs = Set<UUID>()
            reindexFolderRecursively(
                folder,
                into: &index,
                standardizedOwnerRootKey: standardizedOwnerRootKey,
                visitedFolderIDs: &visitedFolderIDs,
                stats: &stats
            )
        }

        @MainActor
        private func reindexFolderRecursively(
            _ folder: FolderViewModel,
            into index: inout FileHierarchyIndex,
            standardizedOwnerRootKey: String,
            visitedFolderIDs: inout Set<UUID>,
            stats: inout ReindexTraversalStats
        ) {
            guard visitedFolderIDs.insert(folder.id).inserted else { return }
            stats.visitedFolderCount += 1
            index.insertFolder(folder, standardizedOwnerRootKey: standardizedOwnerRootKey)

            for child in folder.children {
                switch child {
                case let .folder(subFolder):
                    reindexFolderRecursively(
                        subFolder,
                        into: &index,
                        standardizedOwnerRootKey: standardizedOwnerRootKey,
                        visitedFolderIDs: &visitedFolderIDs,
                        stats: &stats
                    )
                case let .file(fileVM):
                    stats.visitedFileCount += 1
                    index.insertFile(fileVM, standardizedOwnerRootKey: standardizedOwnerRootKey)
                }
            }
        }
    #else
        @MainActor
        private func reindexFolderRecursively(
            _ folder: FolderViewModel,
            into index: inout FileHierarchyIndex,
            standardizedOwnerRootKey: String
        ) {
            var visitedFolderIDs = Set<UUID>()
            reindexFolderRecursively(
                folder,
                into: &index,
                standardizedOwnerRootKey: standardizedOwnerRootKey,
                visitedFolderIDs: &visitedFolderIDs
            )
        }

        @MainActor
        private func reindexFolderRecursively(
            _ folder: FolderViewModel,
            into index: inout FileHierarchyIndex,
            standardizedOwnerRootKey: String,
            visitedFolderIDs: inout Set<UUID>
        ) {
            guard visitedFolderIDs.insert(folder.id).inserted else { return }
            index.insertFolder(folder, standardizedOwnerRootKey: standardizedOwnerRootKey)

            for child in folder.children {
                switch child {
                case let .folder(subFolder):
                    reindexFolderRecursively(
                        subFolder,
                        into: &index,
                        standardizedOwnerRootKey: standardizedOwnerRootKey,
                        visitedFolderIDs: &visitedFolderIDs
                    )
                case let .file(fileVM):
                    index.insertFile(fileVM, standardizedOwnerRootKey: standardizedOwnerRootKey)
                }
            }
        }
    #endif
}
