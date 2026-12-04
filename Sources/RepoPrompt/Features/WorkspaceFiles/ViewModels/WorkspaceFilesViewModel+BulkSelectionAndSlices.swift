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
    /// Bulk select operation - explicitly @MainActor for consistency with deselectFiles
    /// and to ensure selectedFiles mutations are always on the main thread
    @MainActor
    func selectFiles(withPaths paths: [String], allowEmpty: Bool = false, clear: Bool = true) async {
        if paths.isEmpty, !allowEmpty {
            return
        }

        if clear {
            // Clear the current file selection
            await clearSelection()
        }

        // Normalize all paths using the unified helper (keeps absolute paths absolute)
        let normalizedPaths = paths.map { normalizeUserInputPath($0) }

        // Use bulk lookup for efficiency
        let foundFiles = await findFiles(atPaths: normalizedPaths)

        // Batch all additions (already on MainActor, no need to hop)
        performSelectionBatch {
            for (_, fileVM) in foundFiles {
                if !fileVM.isChecked {
                    fileVM.setIsChecked(true)
                }
            }
        }

        // NEW: recompute only branches touched by this batch
        let parentFolders = Array(Set(foundFiles.values.compactMap(\.parentFolder)))
        for parent in parentFolders {
            recomputeAncestorStates(startingAt: parent)
        }
    }

    /// Bulk deselect operation that mirrors selectFiles
    @MainActor
    func deselectFiles(withPaths paths: [String]) async {
        guard !paths.isEmpty else { return }

        // Normalize all paths using the unified helper (keeps absolute paths absolute)
        let normalizedPaths = paths.map { normalizeUserInputPath($0) }

        // Resolve to FileViewModels in bulk
        let foundFiles = await findFiles(atPaths: normalizedPaths)

        // Batch all deselections into a single mutation & cache update (already on MainActor)
        performSelectionBatch {
            for (_, fileVM) in foundFiles {
                if fileVM.isChecked {
                    fileVM.setIsChecked(false)
                }
            }
        }

        // Recompute only affected ancestors (O(depth) each)
        var seen = Set<UUID>()
        for fileVM in foundFiles.values {
            if let parent = fileVM.parentFolder, seen.insert(parent.id).inserted {
                recomputeAncestorStates(startingAt: parent)
            }
        }
    }

    // ------------------------------------------------------------------
    // MARK: Unified bulk path selection helpers (files and folders)

    // ------------------------------------------------------------------

    /// Convert absolute path to the canonical client-facing workspace path.
    private func toAliasPrefixedPath(_ absPath: String) -> String? {
        let stdPath = (absPath as NSString).standardizingPath
        guard let root = visibleWorkspaceRoots()
            .filter({
                let rootPath = $0.standardizedFullPath
                return stdPath == rootPath || stdPath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
            })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        else {
            return nil
        }
        let relative = String(stdPath.dropFirst(root.standardizedFullPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return clientDisplayPath(root: root, relativePath: relative)
    }

    struct SelectionResult {
        let addedFiles: [String] // Alias-prefixed relative paths of added files (e.g., "RootName/path/to/file")
        let removedFiles: [String] // Alias-prefixed relative paths of removed files (e.g., "RootName/path/to/file")
        let invalidPaths: [String] // User input paths that couldn't be resolved
        let resolvedMap: [String: String] // Map from user input to resolved path
    }

    struct SelectionSliceInput {
        let path: String
        let ranges: [LineRange]
    }

    struct SelectionSlicesMutationResult {
        let invalidPaths: [String]
        let resolvedMap: [String: String]
        let snapshot: [UUID: [LineRange]]
    }

    struct SliceMutationPayload {
        let file: FileViewModel
        let relativePath: String
        let ranges: [LineRange]
        let modificationTime: Double
    }

    enum SelectionSliceError: LocalizedError {
        case workspaceUnavailable
        case noWorkspaceLoaded

        var errorDescription: String? {
            switch self {
            case .workspaceUnavailable:
                "Workspace context unavailable – cannot persist selection slices."
            case .noWorkspaceLoaded:
                "No workspace folders are currently loaded."
            }
        }
    }

    func currentPartitionScope() throws -> PartitionScope {
        guard let workspaceID = currentWorkspaceID else {
            throw SelectionSliceError.workspaceUnavailable
        }
        return PartitionScope(workspaceID: workspaceID, tabID: currentTabID)
    }

    /// Bulk select by resolving input paths (files or folders), supporting
    /// relative or absolute inputs. Fuzzy matches are allowed when `exact=false`.
    /// - Parameters:
    ///   - paths: Input file and/or folder paths (relative or absolute)
    ///   - clear: If true, clears current selection before applying additions
    ///   - expandFolders: When true, expands matched folders to all descendant files
    ///   - exact: When true, bypass fuzzy matching for strict selection
    @MainActor
    func selectPaths(
        withPaths paths: [String],
        clear: Bool = false,
        expandFolders: Bool = true,
        exact: Bool = false
    ) async -> SelectionResult {
        let normInputs = paths
            .map { normalizeUserInputPath($0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var resolvedFiles: [FileViewModel] = []
        var resolvedMap: [String: String] = [:]
        var invalid: [String] = []
        var issuesByInput: [String: PathResolutionIssue] = [:]

        let candidateInputs = normInputs.filter { input in
            if let issue = exactPathResolutionIssue(for: input, kind: .either) {
                issuesByInput[input] = issue
                return false
            }
            return true
        }

        let fileHits = await findFiles(atPaths: candidateInputs, profile: .mcpSelection)
        var satisfiedInputs = Set<String>(fileHits.keys)
        resolvedFiles.append(contentsOf: fileHits.values)
        for (inp, vm) in fileHits {
            resolvedMap[inp] = mcpDisplayPath(for: vm)
        }

        let remaining = candidateInputs.filter { !satisfiedInputs.contains($0) }
        var matchedFolders: [FolderViewModel] = []
        var folderResolvedInputs: [String: FolderViewModel] = [:]
        for p in remaining {
            let resolution = resolveFolderInput(p)
            if let folder = resolution.folder {
                matchedFolders.append(folder)
                folderResolvedInputs[p] = folder
            } else if let issue = resolution.issue {
                issuesByInput[p] = issue
            }
        }

        if !exact {
            let unresolved = remaining.filter { folderResolvedInputs[$0] == nil && issuesByInput[$0] == nil }
            if !unresolved.isEmpty {
                let lookupRequests = unresolved.map {
                    WorkspacePathLookupRequest(userPath: $0, profile: .mcpSelection, rootScope: .visibleWorkspace)
                }
                let lookupResults = await workspaceFileContextStore.lookupPaths(lookupRequests)
                for raw in unresolved {
                    guard let lookup = lookupResults[raw] else { continue }
                    let loc = lookup.location
                    if let folder = resolveFolder(rootPath: loc.rootPath, correctedPath: loc.correctedPath) {
                        matchedFolders.append(folder)
                        folderResolvedInputs[raw] = folder
                    } else if let file = resolveFile(rootPath: loc.rootPath, correctedPath: loc.correctedPath) {
                        resolvedFiles.append(file)
                        resolvedMap[raw] = mcpDisplayPath(for: file)
                        satisfiedInputs.insert(raw)
                    }
                }
            }
        }

        if expandFolders, !matchedFolders.isEmpty {
            for folder in matchedFolders {
                resolvedFiles.append(contentsOf: getFilesRecursively(under: folder))
            }
            for (inp, folder) in folderResolvedInputs {
                resolvedMap[inp] = mcpDisplayPath(for: folder)
                satisfiedInputs.insert(inp)
            }
        }

        for p in normInputs where !satisfiedInputs.contains(p) && folderResolvedInputs[p] == nil {
            if let issue = issuesByInput[p] {
                invalid.append(PathResolutionIssueRenderer.message(for: issue))
            } else {
                invalid.append(p)
            }
        }

        let beforeSelectedIDs = Set(selectedFiles.map(\.id))

        if clear {
            await clearSelection()
        }

        await MainActor.run {
            self.performSelectionBatch {
                for file in resolvedFiles where !file.isChecked {
                    file.setIsChecked(true)
                }
            }
        }

        let parentFolders = Array(Set(resolvedFiles.compactMap(\.parentFolder)))
        for parent in parentFolders {
            recomputeAncestorStates(startingAt: parent)
        }

        let afterSelectedIDs = Set(selectedFiles.map(\.id))
        let addedIDs = afterSelectedIDs.subtracting(beforeSelectedIDs)
        let addedAbsPaths = selectedFiles
            .filter { addedIDs.contains($0.id) }
            .map(\.standardizedFullPath)
        let addedPaths = addedAbsPaths.compactMap { toAliasPrefixedPath($0) }

        return SelectionResult(
            addedFiles: addedPaths,
            removedFiles: [],
            invalidPaths: invalid,
            resolvedMap: resolvedMap
        )
    }

    /// Bulk deselect by resolving input paths (files or folders), supporting
    /// relative or absolute inputs. Fuzzy matches are allowed when `exact=false`.
    @MainActor
    func deselectPaths(
        withPaths paths: [String],
        expandFolders: Bool = true,
        exact: Bool = false
    ) async -> SelectionResult {
        let normInputs = paths
            .map { normalizeUserInputPath($0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var resolvedFiles: [FileViewModel] = []
        var resolvedMap: [String: String] = [:]
        var invalid: [String] = []
        var issuesByInput: [String: PathResolutionIssue] = [:]

        let candidateInputs = normInputs.filter { input in
            if let issue = exactPathResolutionIssue(for: input, kind: .either) {
                issuesByInput[input] = issue
                return false
            }
            return true
        }

        let fileHits = await findFiles(atPaths: candidateInputs, profile: .mcpSelection)
        var satisfiedInputs = Set<String>(fileHits.keys)
        resolvedFiles.append(contentsOf: fileHits.values)
        for (inp, vm) in fileHits {
            resolvedMap[inp] = mcpDisplayPath(for: vm)
        }

        let remaining = candidateInputs.filter { !satisfiedInputs.contains($0) }
        var matchedFolders: [FolderViewModel] = []
        var folderResolvedInputs: [String: FolderViewModel] = [:]
        for p in remaining {
            let resolution = resolveFolderInput(p)
            if let folder = resolution.folder {
                matchedFolders.append(folder)
                folderResolvedInputs[p] = folder
            } else if let issue = resolution.issue {
                issuesByInput[p] = issue
            }
        }

        if !exact {
            let unresolved = remaining.filter { folderResolvedInputs[$0] == nil && issuesByInput[$0] == nil }
            if !unresolved.isEmpty {
                let lookupRequests = unresolved.map {
                    WorkspacePathLookupRequest(userPath: $0, profile: .mcpSelection, rootScope: .visibleWorkspace)
                }
                let lookupResults = await workspaceFileContextStore.lookupPaths(lookupRequests)
                for raw in unresolved {
                    guard let lookup = lookupResults[raw] else { continue }
                    let loc = lookup.location
                    if let folder = resolveFolder(rootPath: loc.rootPath, correctedPath: loc.correctedPath) {
                        matchedFolders.append(folder)
                        folderResolvedInputs[raw] = folder
                    } else if let file = resolveFile(rootPath: loc.rootPath, correctedPath: loc.correctedPath) {
                        resolvedFiles.append(file)
                        resolvedMap[raw] = mcpDisplayPath(for: file)
                        satisfiedInputs.insert(raw)
                    }
                }
            }
        }

        if expandFolders, !matchedFolders.isEmpty {
            for folder in matchedFolders {
                resolvedFiles.append(contentsOf: getFilesRecursively(under: folder))
            }
            for (inp, folder) in folderResolvedInputs {
                resolvedMap[inp] = mcpDisplayPath(for: folder)
                satisfiedInputs.insert(inp)
            }
        }

        for p in normInputs where !satisfiedInputs.contains(p) && folderResolvedInputs[p] == nil {
            if let issue = issuesByInput[p] {
                invalid.append(PathResolutionIssueRenderer.message(for: issue))
            } else {
                invalid.append(p)
            }
        }

        let beforeSelectedIDs = Set(selectedFiles.map(\.id))
        let beforeAbs: [UUID: String] = {
            var m: [UUID: String] = [:]
            for f in selectedFiles {
                m[f.id] = f.standardizedFullPath
            }
            return m
        }()

        await MainActor.run {
            self.performSelectionBatch {
                for file in resolvedFiles where file.isChecked {
                    file.setIsChecked(false)
                }
            }
        }

        var seen = Set<UUID>()
        for file in resolvedFiles {
            if let parent = file.parentFolder, seen.insert(parent.id).inserted {
                recomputeAncestorStates(startingAt: parent)
            }
        }

        let afterSelectedIDs = Set(selectedFiles.map(\.id))
        let removedIDs = beforeSelectedIDs.subtracting(afterSelectedIDs)
        let removedAbsPaths = removedIDs.compactMap { beforeAbs[$0] }
        let removedPaths = removedAbsPaths.compactMap { toAliasPrefixedPath($0) }

        return SelectionResult(
            addedFiles: [],
            removedFiles: removedPaths,
            invalidPaths: invalid,
            resolvedMap: resolvedMap
        )
    }

    struct SliceHydrationMetadata {
        let rootKey: String
        let relativeKey: String
        let ranges: [LineRange]
        let modificationTime: Double
    }

    func standardizedStoredSelectionPath(_ path: String) -> String {
        StandardizedPath.absolute(path)
    }

    private func standardizedStoredSelectionPaths(_ paths: [String]) -> [String] {
        paths.map(standardizedStoredSelectionPath)
    }

    /// Normalizes persisted slice keys once at ingestion so downstream consumers stay on the
    /// canonical fast path. If legacy data contains both canonical and non-canonical keys for
    /// the same file, the canonical key wins; multiple non-canonical variants are merged.
    func standardizedStoredSelectionSlices(_ slices: [String: [LineRange]]) -> [String: [LineRange]] {
        guard !slices.isEmpty else { return [:] }

        var canonical: [String: [LineRange]] = [:]
        var legacyFallbacks: [String: [LineRange]] = [:]

        for (path, ranges) in slices where !ranges.isEmpty {
            let standardized = standardizedStoredSelectionPath(path)
            let normalizedRanges = SliceRangeMath.normalize(ranges)
            guard !normalizedRanges.isEmpty else { continue }
            if path == standardized {
                canonical[standardized] = normalizedRanges
                continue
            }

            if var existing = legacyFallbacks[standardized] {
                existing.append(contentsOf: normalizedRanges)
                legacyFallbacks[standardized] = SliceRangeMath.normalize(existing)
            } else {
                legacyFallbacks[standardized] = normalizedRanges
            }
        }

        for (path, ranges) in legacyFallbacks where canonical[path] == nil {
            canonical[path] = ranges
        }
        return canonical
    }

    @MainActor
    func replaceInMemorySliceMirror(from stored: StoredSelection) {
        #if DEBUG
            let currentSlicesBefore = sliceStoreCounts(currentSlicesByRoot)
            let requestedSlices = standardizedStoredSelectionSlices(stored.slices)
            let requestedRangeCount = requestedSlices.values.reduce(0) { $0 + $1.count }
        #else
            let requestedSlices = standardizedStoredSelectionSlices(stored.slices)
        #endif
        var nextSlicesByRoot: [String: [String: PartitionStore.StoredSlices]] = [:]

        for (path, ranges) in requestedSlices {
            guard let file = fileHierarchyIndex.filesByFullPath[path] else { continue }
            let normalizedRanges = SliceRangeMath.normalize(ranges)
            guard !normalizedRanges.isEmpty else { continue }
            nextSlicesByRoot[file.standardizedRootFolderPath, default: [:]][file.standardizedRelativePath] = PartitionStore.StoredSlices(
                ranges: normalizedRanges,
                fileModificationTime: file.modificationDate.timeIntervalSince1970,
                anchors: nil
            )
        }

        currentSlicesByRoot = nextSlicesByRoot
        let projection: [UUID: [LineRange]] = if selectedFiles.isEmpty {
            [:]
        } else {
            SelectionSliceCoordinator.buildFileIDProjection(
                from: currentSlicesByRoot,
                files: selectedFiles.map(workspaceFileRecordForSliceProjection)
            )
        }
        if projection != selectionSlicesByFileID {
            replaceSelectionSlicesByFileID(projection)
        }

        #if DEBUG
            let currentSlicesAfter = sliceStoreCounts(currentSlicesByRoot)
            let projectionRangeCount = projection.values.reduce(0) { $0 + $1.count }
            restorePerfRecorder.event(
                "selection.applyStoredSelection.sliceMirror",
                fields: [
                    "requestedSliceFiles": "\(requestedSlices.count)",
                    "requestedSliceRanges": "\(requestedRangeCount)",
                    "currentSlicesBeforeFiles": "\(currentSlicesBefore.files)",
                    "currentSlicesBeforeRanges": "\(currentSlicesBefore.ranges)",
                    "currentSlicesAfterFiles": "\(currentSlicesAfter.files)",
                    "currentSlicesAfterRanges": "\(currentSlicesAfter.ranges)",
                    "projectionAfterFiles": "\(projection.count)",
                    "projectionAfterRanges": "\(projectionRangeCount)",
                    "selectedFiles": "\(selectedFiles.count)",
                    "currentTabID": restorePerfRecorder.shortID(currentTabID)
                ]
            )
        #endif
    }

    #if DEBUG
        private func sliceStoreCounts(_ store: [String: [String: PartitionStore.StoredSlices]]) -> (files: Int, ranges: Int) {
            let files = store.values.reduce(0) { $0 + $1.count }
            let ranges = store.values.reduce(0) { total, root in
                total + root.values.reduce(0) { $0 + $1.ranges.count }
            }
            return (files, ranges)
        }
    #endif

    @MainActor
    func hydrateSlicesForActiveTab(from tabSelection: StoredSelection) async {
        #if DEBUG
            let hydrateSlicesStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var hydrateSlicesOutcome = "completed"
            var hydrateSlicesRootCount = rootFolders.count
            var hydrateSlicesRequestedFiles = tabSelection.slices.count
            var hydrateSlicesResolvedFiles = 0
            var hydrateSlicesLoadedPartitionFiles = 0
            var hydrateSlicesPendingPersistRoots = 0
            var hydrateSlicesPendingPersistFiles = 0
            defer {
                restorePerfRecorder.event(
                    "selection.hydrateSlices",
                    fields: [
                        "rootCount": "\(hydrateSlicesRootCount)",
                        "requestedSliceFiles": "\(hydrateSlicesRequestedFiles)",
                        "resolvedSliceFiles": "\(hydrateSlicesResolvedFiles)",
                        "loadedPartitionFiles": "\(hydrateSlicesLoadedPartitionFiles)",
                        "pendingPersistRoots": "\(hydrateSlicesPendingPersistRoots)",
                        "pendingPersistFiles": "\(hydrateSlicesPendingPersistFiles)",
                        "outcome": hydrateSlicesOutcome,
                        "duration": hydrateSlicesStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        guard !rootFolders.isEmpty else {
            #if DEBUG
                hydrateSlicesOutcome = "noRoots"
            #endif
            currentSlicesByRoot.removeAll()
            requestSelectionSliceSnapshotRebuild(reason: "hydrateSlices.noRoots")
            return
        }

        guard let scope = try? currentPartitionScope() else {
            #if DEBUG
                hydrateSlicesOutcome = "noScope"
            #endif
            currentSlicesByRoot.removeAll()
            requestSelectionSliceSnapshotRebuild(reason: "hydrateSlices.noScope")
            return
        }

        let rootPaths = rootFolders.map(\.standardizedFullPath)
        #if DEBUG
            hydrateSlicesRootCount = rootPaths.count
        #endif
        let normalizedSlices = standardizedStoredSelectionSlices(tabSelection.slices)
        if !normalizedSlices.isEmpty {
            _ = await findFiles(atPaths: Array(normalizedSlices.keys), profile: .mcpSelection)
        }
        let sliceMetadata: [SliceHydrationMetadata] = normalizedSlices.compactMap { entry in
            let standardizedFull = entry.key
            guard let vm = fileHierarchyIndex.filesByFullPath[standardizedFull] else { return nil }
            let rootKey = vm.standardizedRootFolderPath
            let relKey = vm.standardizedRelativePath
            let normalized = SliceRangeMath.normalize(entry.value)
            return SliceHydrationMetadata(
                rootKey: rootKey,
                relativeKey: relKey,
                ranges: normalized,
                modificationTime: vm.modificationDate.timeIntervalSince1970
            )
        }
        #if DEBUG
            hydrateSlicesResolvedFiles = sliceMetadata.count
        #endif

        let selectionSliceCoordinator = selectionSliceCoordinator
        let loadTask = Task.detached(priority: .utility) { () -> (
            [String: [String: PartitionStore.StoredSlices]],
            [String: [String: PartitionStore.SliceUpdate]]
        ) in
            var next: [String: [String: PartitionStore.StoredSlices]] = [:]
            var loadedByRoot: [String: [String: PartitionStore.StoredSlices]] = [:]

            for rootPath in rootPaths {
                let data = await selectionSliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
                next[rootPath] = data
                loadedByRoot[rootPath] = data
            }

            var toPersist: [String: [String: PartitionStore.SliceUpdate]] = [:]
            let desiredByRoot = Dictionary(grouping: sliceMetadata, by: \.rootKey)

            for rootPath in rootPaths {
                let desiredRoot = Dictionary(
                    uniqueKeysWithValues: (desiredByRoot[rootPath] ?? []).map { ($0.relativeKey, $0) }
                )
                let existingRoot = loadedByRoot[rootPath] ?? [:]

                for relativeKey in existingRoot.keys where desiredRoot[relativeKey] == nil {
                    var stored = next[rootPath] ?? [:]
                    stored.removeValue(forKey: relativeKey)
                    next[rootPath] = stored

                    var updates = toPersist[rootPath] ?? [:]
                    updates[relativeKey] = PartitionStore.SliceUpdate(
                        ranges: [],
                        fileModificationTime: nil,
                        anchors: []
                    )
                    toPersist[rootPath] = updates
                }

                for payload in desiredRoot.values {
                    guard !payload.ranges.isEmpty else { continue }

                    let existing = existingRoot[payload.relativeKey]
                    let existingRanges = existing.map { SliceRangeMath.normalize($0.ranges) } ?? []
                    let shouldInsert = existing == nil
                    let shouldReplace = existing != nil && existingRanges != payload.ranges
                    guard shouldInsert || shouldReplace else { continue }

                    var stored = next[rootPath] ?? [:]
                    stored[payload.relativeKey] = PartitionStore.StoredSlices(
                        ranges: payload.ranges,
                        fileModificationTime: payload.modificationTime,
                        anchors: shouldReplace ? nil : existing?.anchors
                    )
                    next[rootPath] = stored

                    var updates = toPersist[rootPath] ?? [:]
                    updates[payload.relativeKey] = PartitionStore.SliceUpdate(
                        ranges: payload.ranges,
                        fileModificationTime: payload.modificationTime,
                        anchors: shouldReplace ? [] : nil
                    )
                    toPersist[rootPath] = updates
                }
            }
            return (next, toPersist)
        }

        let (snapshot, pendingPersist) = await loadTask.value
        #if DEBUG
            hydrateSlicesLoadedPartitionFiles = snapshot.values.reduce(0) { $0 + $1.count }
            hydrateSlicesPendingPersistRoots = pendingPersist.count
            hydrateSlicesPendingPersistFiles = pendingPersist.values.reduce(0) { $0 + $1.count }
        #endif

        guard !Task.isCancelled else {
            #if DEBUG
                hydrateSlicesOutcome = "cancelled"
            #endif
            return
        }
        guard currentTabID == scope.tabID else {
            #if DEBUG
                hydrateSlicesOutcome = "staleTab"
            #endif
            return
        }

        await applySlicesSnapshot(snapshot: snapshot, pendingPersist: pendingPersist, scope: scope)
    }

    @MainActor
    private func applySlicesSnapshot(
        snapshot: [String: [String: PartitionStore.StoredSlices]],
        pendingPersist: [String: [String: PartitionStore.SliceUpdate]],
        scope: PartitionScope
    ) async {
        #if DEBUG
            let applySlicesSnapshotStartMS = restorePerfRecorder.timestampMSIfEnabled()
            defer {
                restorePerfRecorder.event(
                    "selection.applySlicesSnapshot",
                    fields: [
                        "rootCount": "\(snapshot.count)",
                        "snapshotFiles": "\(snapshot.values.reduce(0) { $0 + $1.count })",
                        "pendingPersistRoots": "\(pendingPersist.count)",
                        "pendingPersistFiles": "\(pendingPersist.values.reduce(0) { $0 + $1.count })",
                        "duration": applySlicesSnapshotStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        currentSlicesByRoot = snapshot
        requestSelectionSliceSnapshotRebuild(reason: "applySlicesSnapshot")

        guard !pendingPersist.isEmpty else { return }

        for (rootPath, updates) in pendingPersist {
            do {
                _ = try await selectionSliceCoordinator.applyPartitionUpdates(
                    forRootPath: rootPath,
                    scope: scope,
                    updates: updates,
                    mode: .setPaths
                )
            } catch {
                if Self.isLoggingEnabled {
                    print("Failed to persist slices during hydrate for root \(rootPath): \(error)")
                }
            }
        }
    }

    static let sliceTimestampTolerance: Double = 0.000_5

    @MainActor
    func onActiveTabChangedFast(_ tab: ComposeTabState) {
        #if DEBUG
            let activeTabFastStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        setActiveTabID(tab.id)
        removeAllSelectionSlices()
        requestSelectionSliceSnapshotRebuild(reason: "activeTabChanged.fast")
        #if DEBUG
            restorePerfRecorder.event(
                "selection.activeTabChanged.fast",
                fields: [
                    "tabID": restorePerfRecorder.shortID(tab.id),
                    "duration": activeTabFastStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    @MainActor
    func onActiveTabChangedHeavy(
        for tabID: UUID,
        selection: StoredSelection
    ) async {
        #if DEBUG
            let activeTabHeavyStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var activeTabHeavyOutcome = "completed"
            defer {
                restorePerfRecorder.event(
                    "selection.activeTabChanged.heavy",
                    fields: [
                        "tabID": restorePerfRecorder.shortID(tabID),
                        "selectedPaths": "\(selection.selectedPaths.count)",
                        "sliceFiles": "\(selection.slices.count)",
                        "outcome": activeTabHeavyOutcome,
                        "duration": activeTabHeavyStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        guard currentTabID == tabID else {
            #if DEBUG
                activeTabHeavyOutcome = "staleTab"
            #endif
            return
        }
        await applyStoredSelection(selection)
        guard !Task.isCancelled else {
            #if DEBUG
                activeTabHeavyOutcome = "cancelled"
            #endif
            return
        }
        guard currentTabID == tabID else {
            #if DEBUG
                activeTabHeavyOutcome = "staleTab"
            #endif
            return
        }
        await hydrateSlicesForActiveTab(from: selection)
    }

    @MainActor
    func onActiveTabChanged(_ tab: ComposeTabState) async {
        onActiveTabChangedFast(tab)
        await onActiveTabChangedHeavy(for: tab.id, selection: tab.selection)
    }

    @MainActor
    private func sliceAnchorContent(for file: FileViewModel) async -> String? {
        let snapshot = await file.cachedContentSnapshot()
        if let content = snapshot.content, snapshot.isFresh {
            return content
        }
        if let loaded = await file.latestContent {
            return loaded
        }

        let rootKey = file.standardizedRootFolderPath
        let relKey = file.standardizedRelativePath
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey] else { return nil }
        return try? await workspaceFileContextStore.readContent(rootID: workspaceRoot.id, relativePath: relKey)
    }

    @MainActor
    private func buildAnchorsByRelativePath(
        for payloads: [SliceMutationPayload]
    ) async -> [String: [SliceAnchor]] {
        guard !payloads.isEmpty else { return [:] }

        var mergedRangesByPath: [String: [LineRange]] = [:]
        var fileByPath: [String: FileViewModel] = [:]

        for payload in payloads {
            mergedRangesByPath[payload.relativePath, default: []].append(contentsOf: payload.ranges)
            fileByPath[payload.relativePath] = payload.file
        }

        var result: [String: [SliceAnchor]] = [:]
        for (relativePath, ranges) in mergedRangesByPath {
            let normalized = SliceRangeMath.normalize(ranges)
            guard !normalized.isEmpty else { continue }
            guard let file = fileByPath[relativePath] else { continue }
            guard let content = await sliceAnchorContent(for: file) else { continue }

            let anchors = await Task.detached(priority: .utility) {
                SliceRebaseEngine.buildAnchors(content: content, ranges: normalized)
            }.value
            if !anchors.isEmpty {
                result[relativePath] = anchors
            }
        }

        return result
    }

    @MainActor
    func setSelectionSlices(
        entries: [SelectionSliceInput],
        mode: SliceMutationMode,
        persistWorkspace: Bool = true
    ) async throws -> SelectionSlicesMutationResult {
        guard !rootFolders.isEmpty else {
            throw SelectionSliceError.noWorkspaceLoaded
        }

        let scope = try currentPartitionScope()

        if entries.isEmpty {
            if mode == .set {
                let roots = Set(rootFolders.map(\.standardizedFullPath))
                for rootPath in roots {
                    let post = try await selectionSliceCoordinator.applyPartitionUpdates(
                        forRootPath: rootPath,
                        scope: scope,
                        updates: [:],
                        mode: .set
                    )
                    if post.isEmpty {
                        currentSlicesByRoot.removeValue(forKey: rootPath)
                    } else {
                        currentSlicesByRoot[rootPath] = post
                    }
                }
                requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
                if persistWorkspace {
                    requestWorkspaceSaveDebounced()
                }
            }

            return SelectionSlicesMutationResult(
                invalidPaths: [],
                resolvedMap: [:],
                snapshot: selectionSlicesByFileID
            )
        }

        let normalizedInputs = entries.map { normalizeUserInputPath($0.path) }
        let lookup = await findFiles(atPaths: normalizedInputs, profile: .mcpSelection)

        var invalid: [String] = []
        var resolved: [String: String] = [:]

        var grouped: [String: [SliceMutationPayload]] = [:]

        for (index, entry) in entries.enumerated() {
            let normalized = normalizedInputs[index]
            guard let fileVM = lookup[normalized] else {
                invalid.append(entry.path)
                continue
            }

            let rootKey = fileVM.standardizedRootFolderPath
            let relKey = fileVM.standardizedRelativePath
            let payload = SliceMutationPayload(
                file: fileVM,
                relativePath: relKey,
                ranges: entry.ranges,
                modificationTime: fileVM.modificationDate.timeIntervalSince1970
            )
            grouped[rootKey, default: []].append(payload)
            resolved[entry.path] = mcpDisplayPath(for: fileVM)
        }

        if grouped.isEmpty {
            if mode == .set {
                let roots = Set(rootFolders.map(\.standardizedFullPath))
                for rootPath in roots {
                    let post = try await selectionSliceCoordinator.applyPartitionUpdates(
                        forRootPath: rootPath,
                        scope: scope,
                        updates: [:],
                        mode: .set
                    )
                    if post.isEmpty {
                        currentSlicesByRoot.removeValue(forKey: rootPath)
                    } else {
                        currentSlicesByRoot[rootPath] = post
                    }
                }
                requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
                if persistWorkspace {
                    requestWorkspaceSaveDebounced()
                }
            }

            return SelectionSlicesMutationResult(
                invalidPaths: invalid,
                resolvedMap: resolved,
                snapshot: selectionSlicesByFileID
            )
        }

        var filesToSelect = Set<FileViewModel>()
        var anchorsByRoot: [String: [String: [SliceAnchor]]] = [:]
        if mode != .remove {
            for (rootPath, payloads) in grouped {
                anchorsByRoot[rootPath] = await buildAnchorsByRelativePath(for: payloads)
            }
        }

        switch mode {
        case .set:
            let rootPaths = Set(rootFolders.map(\.standardizedFullPath))
            var newMap: [String: [String: PartitionStore.StoredSlices]] = [:]

            for rootPath in rootPaths {
                let payloads = grouped[rootPath] ?? []
                let anchorMap = anchorsByRoot[rootPath] ?? [:]
                var updates: [String: PartitionStore.SliceUpdate] = [:]
                for payload in payloads {
                    if payload.ranges.isEmpty {
                        updates[payload.relativePath] = PartitionStore.SliceUpdate(
                            ranges: [],
                            fileModificationTime: payload.modificationTime,
                            anchors: nil
                        )
                    } else {
                        var update = updates[payload.relativePath] ?? PartitionStore.SliceUpdate(
                            ranges: [],
                            fileModificationTime: payload.modificationTime,
                            anchors: anchorMap[payload.relativePath]
                        )
                        update.ranges.append(contentsOf: payload.ranges)
                        update.fileModificationTime = payload.modificationTime
                        update.anchors = anchorMap[payload.relativePath]
                        updates[payload.relativePath] = update
                    }
                }

                let post = try await selectionSliceCoordinator.applyPartitionUpdates(
                    forRootPath: rootPath,
                    scope: scope,
                    updates: updates,
                    mode: .set
                )

                if !post.isEmpty {
                    newMap[rootPath] = post
                }

                if !payloads.isEmpty {
                    for payload in payloads {
                        if let entry = post[payload.relativePath], !entry.ranges.isEmpty {
                            if !payload.file.isChecked {
                                filesToSelect.insert(payload.file)
                            }
                            // Clean transition from codemap → selected
                            removeCodemapFile(payload.file)
                        }
                    }
                }
            }

            currentSlicesByRoot = newMap

        case .setPaths:
            // File-scoped replacement: replace slices only for specified files
            var map = currentSlicesByRoot

            for (rootPath, payloads) in grouped {
                let anchorMap = anchorsByRoot[rootPath] ?? [:]
                var updates: [String: PartitionStore.SliceUpdate] = [:]
                for payload in payloads {
                    if payload.ranges.isEmpty {
                        updates[payload.relativePath] = PartitionStore.SliceUpdate(
                            ranges: [],
                            fileModificationTime: payload.modificationTime,
                            anchors: nil
                        )
                    } else {
                        var update = updates[payload.relativePath] ?? PartitionStore.SliceUpdate(
                            ranges: [],
                            fileModificationTime: payload.modificationTime,
                            anchors: anchorMap[payload.relativePath]
                        )
                        update.ranges.append(contentsOf: payload.ranges)
                        update.fileModificationTime = payload.modificationTime
                        update.anchors = anchorMap[payload.relativePath]
                        updates[payload.relativePath] = update
                    }
                }

                let post = try await selectionSliceCoordinator.applyPartitionUpdates(
                    forRootPath: rootPath,
                    scope: scope,
                    updates: updates,
                    mode: .setPaths
                )

                if post.isEmpty {
                    map.removeValue(forKey: rootPath)
                } else {
                    map[rootPath] = post
                }

                for payload in payloads {
                    if let entry = post[payload.relativePath], !entry.ranges.isEmpty {
                        if !payload.file.isChecked {
                            filesToSelect.insert(payload.file)
                        }
                        // Clean transition from codemap → selected
                        removeCodemapFile(payload.file)
                    }
                }
            }

            currentSlicesByRoot = map

        case .add, .remove:
            var map = currentSlicesByRoot
            for (rootPath, payloads) in grouped {
                let anchorMap = anchorsByRoot[rootPath] ?? [:]
                var updates: [String: PartitionStore.SliceUpdate] = [:]
                for payload in payloads {
                    if payload.ranges.isEmpty {
                        updates[payload.relativePath] = PartitionStore.SliceUpdate(
                            ranges: [],
                            fileModificationTime: payload.modificationTime,
                            anchors: nil
                        )
                    } else {
                        var update = updates[payload.relativePath] ?? PartitionStore.SliceUpdate(
                            ranges: [],
                            fileModificationTime: payload.modificationTime,
                            anchors: anchorMap[payload.relativePath]
                        )
                        update.ranges.append(contentsOf: payload.ranges)
                        update.fileModificationTime = payload.modificationTime
                        if mode != .remove {
                            update.anchors = anchorMap[payload.relativePath]
                        } else {
                            update.anchors = nil
                        }
                        updates[payload.relativePath] = update
                    }
                }

                let post = try await selectionSliceCoordinator.applyPartitionUpdates(
                    forRootPath: rootPath,
                    scope: scope,
                    updates: updates,
                    mode: mode
                )

                if post.isEmpty {
                    map.removeValue(forKey: rootPath)
                } else {
                    map[rootPath] = post
                }

                if mode != .remove {
                    for payload in payloads {
                        if let entry = post[payload.relativePath], !entry.ranges.isEmpty {
                            if !payload.file.isChecked {
                                filesToSelect.insert(payload.file)
                            }
                            // Clean transition from codemap → selected
                            removeCodemapFile(payload.file)
                        }
                    }
                }
            }

            currentSlicesByRoot = map
        }

        if persistWorkspace {
            requestWorkspaceSaveDebounced()
        }

        if !filesToSelect.isEmpty {
            let pending = filesToSelect.filter { !$0.isChecked }
            if !pending.isEmpty {
                let parents = Array(Set(pending.compactMap(\.parentFolder)))
                performSelectionBatch {
                    for file in pending where !file.isChecked {
                        file.setIsChecked(true)
                    }
                }
                for parent in parents {
                    recomputeAncestorStates(startingAt: parent)
                }
            }
        }

        requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")

        return SelectionSlicesMutationResult(
            invalidPaths: invalid,
            resolvedMap: resolved,
            snapshot: selectionSlicesByFileID
        )
    }

    @MainActor
    func clearSelectionSlices(for file: FileViewModel) async throws {
        guard !rootFolders.isEmpty else {
            throw SelectionSliceError.noWorkspaceLoaded
        }

        let scope = try currentPartitionScope()
        let rootKey = file.standardizedRootFolderPath
        let relKey = file.standardizedRelativePath

        let storedBefore = currentSlicesByRoot[rootKey]?[relKey]
        let selectionBefore = selectionSlicesByFileID[file.id]

        // Exit early when there's nothing to remove
        if storedBefore == nil, selectionBefore == nil {
            return
        }

        let updates: [String: PartitionStore.SliceUpdate] = [
            relKey: PartitionStore.SliceUpdate(
                ranges: [],
                fileModificationTime: file.modificationDate.timeIntervalSince1970
            )
        ]

        let post = try await selectionSliceCoordinator.applyPartitionUpdates(
            forRootPath: rootKey,
            scope: scope,
            updates: updates,
            mode: .remove
        )

        if post.isEmpty {
            currentSlicesByRoot.removeValue(forKey: rootKey)
        } else {
            currentSlicesByRoot[rootKey] = post
        }

        requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")

        requestWorkspaceSaveDebounced()
    }

    @MainActor
    func getSelectionSlicesSnapshot() -> [UUID: [LineRange]] {
        selectionSlicesByFileID
    }

    @MainActor
    func selectionSlices(for file: FileViewModel) -> [LineRange]? {
        selectionSlicesByFileID[file.id]
    }

    @MainActor
    func selectionSlicesDisplayMap(filePathDisplay: FilePathDisplay) -> [String: [LineRange]] {
        guard !selectionSlicesByFileID.isEmpty else { return [:] }

        let multipleRoots = Set(selectedFiles.map(\.rootFolderPath)).count > 1
        var result: [String: [LineRange]] = [:]

        for file in selectedFiles {
            guard let ranges = selectionSlicesByFileID[file.id], !ranges.isEmpty else { continue }
            let key: String = switch filePathDisplay {
            case .full:
                file.fullPath
            case .relative:
                multipleRoots ? file.uniqueRelativePath : file.relativePath
            }
            result[key] = ranges
        }

        return result
    }

    @MainActor
    func withDeferredSelectionSliceSnapshotRebuild<T>(
        reason: String,
        operation: () async throws -> T
    ) async rethrows -> T {
        sliceSnapshotRebuildDeferralDepth += 1
        defer {
            sliceSnapshotRebuildDeferralDepth = max(0, sliceSnapshotRebuildDeferralDepth - 1)
            if sliceSnapshotRebuildDeferralDepth == 0 {
                flushDeferredSelectionSliceSnapshotRebuildIfNeeded(reason: reason)
            }
        }
        return try await operation()
    }

    @MainActor
    func requestSelectionSliceSnapshotRebuild(reason: String) {
        guard sliceSnapshotRebuildDeferralDepth == 0 else {
            sliceSnapshotRebuildPending = true
            #if DEBUG
                sliceSnapshotRebuildPendingReasons.insert(reason)
                restorePerfRecorder.event(
                    "selection.rebuildSlicesSnapshot",
                    fields: [
                        "mode": "deferredRequest",
                        "reason": reason,
                        "deferralDepth": "\(sliceSnapshotRebuildDeferralDepth)",
                        "pendingReasons": sliceSnapshotRebuildPendingReasons.sorted().joined(separator: ",")
                    ]
                )
            #endif
            return
        }

        performSelectionSlicesSnapshotRebuild(
            reason: reason,
            mode: "immediate",
            pendingReasons: []
        )
    }

    @MainActor
    private func flushDeferredSelectionSliceSnapshotRebuildIfNeeded(reason: String) {
        guard sliceSnapshotRebuildDeferralDepth == 0 else { return }
        guard sliceSnapshotRebuildPending else { return }
        #if DEBUG
            let pendingReasons = sliceSnapshotRebuildPendingReasons
            sliceSnapshotRebuildPendingReasons.removeAll()
        #else
            let pendingReasons = Set<String>()
        #endif
        sliceSnapshotRebuildPending = false
        performSelectionSlicesSnapshotRebuild(
            reason: reason,
            mode: "deferredFlush",
            pendingReasons: pendingReasons
        )
    }

    @MainActor
    private func performSelectionSlicesSnapshotRebuild(
        reason: String,
        mode: String,
        pendingReasons: Set<String>
    ) {
        #if DEBUG
            let rebuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var snapshotFiles = 0
            defer {
                restorePerfRecorder.event(
                    "selection.rebuildSlicesSnapshot",
                    fields: [
                        "mode": mode,
                        "reason": reason,
                        "pendingReasons": pendingReasons.sorted().joined(separator: ","),
                        "selectedFiles": "\(selectedFiles.count)",
                        "snapshotFiles": "\(snapshotFiles)",
                        "duration": rebuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        guard !selectedFiles.isEmpty else {
            if !selectionSlicesByFileID.isEmpty {
                replaceSelectionSlicesByFileID([:])
            }
            return
        }

        let snapshot = SelectionSliceCoordinator.buildFileIDProjection(
            from: currentSlicesByRoot,
            files: selectedFiles.map(workspaceFileRecordForSliceProjection)
        )
        #if DEBUG
            snapshotFiles = snapshot.count
        #endif

        if snapshot != selectionSlicesByFileID {
            replaceSelectionSlicesByFileID(snapshot)
        }
    }

    private nonisolated func workspaceFileRecordForSliceProjection(_ file: FileViewModel) -> WorkspaceFileRecord {
        WorkspaceFileRecord(
            id: file.id,
            rootID: file.rootIdentifier,
            name: file.name,
            relativePath: file.relativePath,
            fullPath: file.fullPath,
            parentFolderID: file.parentFolder?.id,
            modificationDate: file.modificationDate
        )
    }

    func searchFiles(
        pattern: String,
        isRegex: Bool = false,
        caseInsensitive: Bool = false
    ) async throws -> [SearchMatch] {
        try await fileSearchActor.search(
            pattern: pattern,
            isRegex: isRegex,
            options: SearchOptions(caseInsensitive: caseInsensitive),
            in: getAllFileViewModels()
        )
    }

    // MARK: – Unified search facade –––––––––––––––––––––––––––––––––––––

    private static func searchAutoCorrectionWarning(isRegex: Bool) -> String {
        if isRegex {
            return "The content-search pattern was auto-corrected before running. Results may reflect a repaired or escaped version of the requested regex rather than the exact pattern you entered."
        }
        return "The content-search pattern was auto-corrected before running. Results may reflect a de-escaped literal interpretation of the text you entered."
    }

    private func pathSearchAliasByRootPath(for rootScope: LookupRootScope) -> [String: String]? {
        let scopedRootPaths = Set(roots(in: rootScope).map(\.standardizedFullPath))
        let visibleRoots = visibleWorkspaceRoots().filter { scopedRootPaths.contains($0.standardizedFullPath) }
        guard visibleRoots.count > 1 else { return nil }

        let nameCounts = Dictionary(grouping: visibleRoots, by: { $0.name.lowercased() })
        var aliasByRootPath: [String: String] = [:]
        for root in visibleRoots {
            guard !root.name.isEmpty,
                  nameCounts[root.name.lowercased()]?.count == 1 else { continue }
            aliasByRootPath[root.standardizedFullPath] = root.name
        }
        return aliasByRootPath.isEmpty ? nil : aliasByRootPath
    }

    func search(
        pattern: String,
        mode: SearchMode = .auto,
        isRegex: Bool = false,
        caseInsensitive: Bool = false,
        maxPaths: Int = 100,
        maxMatches: Int = 250,
        paths: [String]? = nil,
        includeExtensions: [String] = [],
        excludePatterns: [String] = [],
        contextLines: Int = 0,
        wholeWord: Bool = false,
        countOnly: Bool = false,
        fuzzySpaceMatching: Bool = true,
        allowLiteralUnescapeFallback: Bool = true,
        rootScope: LookupRootScope = .allLoaded
    ) async throws -> SearchResults {
        if rootFolders.isEmpty {
            let msg = "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
            throw FileManagerError.fileSystemServiceNotFoundWithContext(msg)
        }

        return try await StoreBackedWorkspaceSearch.search(
            pattern: pattern,
            mode: mode,
            isRegex: isRegex,
            caseInsensitive: caseInsensitive,
            maxPaths: maxPaths,
            maxMatches: maxMatches,
            paths: paths,
            includeExtensions: includeExtensions,
            excludePatterns: excludePatterns,
            contextLines: contextLines,
            wholeWord: wholeWord,
            countOnly: countOnly,
            fuzzySpaceMatching: fuzzySpaceMatching,
            allowLiteralUnescapeFallback: allowLiteralUnescapeFallback,
            rootScope: rootScope,
            store: workspaceFileContextStore,
            workspaceManager: workspaceManager
        )
    }
}
