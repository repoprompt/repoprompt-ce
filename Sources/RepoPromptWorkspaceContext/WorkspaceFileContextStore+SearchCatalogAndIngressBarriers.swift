import Combine
import CoreServices
import Dispatch
import Foundation
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

extension WorkspaceFileContextStore {
    func buildAuthoritativeCatalogComponents(
        roots: [WorkspaceRootRecord]
    ) -> AuthoritativeCatalogComponents {
        Self.buildAuthoritativeCatalogComponents(
            roots: roots,
            filesByID: filesByID,
            foldersByID: foldersByID,
            managedOnlyFileIDs: managedOnlyFileIDs,
            managedOnlyFolderIDs: managedOnlyFolderIDs
        )
    }

    static func buildAuthoritativeCatalogComponents(
        roots: [WorkspaceRootRecord],
        filesByID: [UUID: WorkspaceFileRecord],
        foldersByID: [UUID: WorkspaceFolderRecord],
        managedOnlyFileIDs: Set<UUID>,
        managedOnlyFolderIDs: Set<UUID>
    ) -> AuthoritativeCatalogComponents {
        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let allowedRootIDs = Set(rootsByID.keys)
        let filePrecedes: (WorkspaceFileRecord, WorkspaceFileRecord) -> Bool = roots.count == 1
            ? Self.searchRootCatalogFilePrecedes
            : Self.searchCatalogFilePrecedes
        #if DEBUG
            let filterStart = WorkspaceFileSearchDebugTiming.now()
            let filteredFiles = filesByID.values
                .filter { allowedRootIDs.contains($0.rootID) && !managedOnlyFileIDs.contains($0.id) }
            let filteredFolders = foldersByID.values
                .filter { allowedRootIDs.contains($0.rootID) && !managedOnlyFolderIDs.contains($0.id) }
            let filterEnd = WorkspaceFileSearchDebugTiming.now()
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordFilter(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(since: filterStart, through: filterEnd)
            )
            let sortStart = WorkspaceFileSearchDebugTiming.now()
            let fileSortStart = WorkspaceFileSearchDebugTiming.now()
            let files = filteredFiles.sorted(by: filePrecedes)
            let fileSortEnd = WorkspaceFileSearchDebugTiming.now()
            let folderSortStart = WorkspaceFileSearchDebugTiming.now()
            let folders = filteredFolders.sorted(by: Self.searchCatalogFolderPrecedes)
            let folderSortEnd = WorkspaceFileSearchDebugTiming.now()
            let sortEnd = WorkspaceFileSearchDebugTiming.now()
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordSort(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(since: sortStart, through: sortEnd),
                fileNanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: fileSortStart,
                    through: fileSortEnd
                ),
                folderNanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: folderSortStart,
                    through: folderSortEnd
                ),
                fileInputCount: filteredFiles.count,
                folderInputCount: filteredFolders.count
            )
            let materializationStart = WorkspaceFileSearchDebugTiming.now()
            let entries = files.compactMap { file -> WorkspaceSearchCatalogEntry? in
                guard let root = rootsByID[file.rootID] else { return nil }
                return WorkspaceSearchCatalogEntry(file: file, root: root)
            }
            let materializationEnd = WorkspaceFileSearchDebugTiming.now()
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordMaterialization(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: materializationStart,
                    through: materializationEnd
                )
            )
        #else
            let files = filesByID.values
                .filter { allowedRootIDs.contains($0.rootID) && !managedOnlyFileIDs.contains($0.id) }
                .sorted(by: filePrecedes)
            let folders = foldersByID.values
                .filter { allowedRootIDs.contains($0.rootID) && !managedOnlyFolderIDs.contains($0.id) }
                .sorted(by: Self.searchCatalogFolderPrecedes)
            let entries = files.compactMap { file -> WorkspaceSearchCatalogEntry? in
                guard let root = rootsByID[file.rootID] else { return nil }
                return WorkspaceSearchCatalogEntry(file: file, root: root)
            }
        #endif
        return AuthoritativeCatalogComponents(files: files, folders: folders, entries: entries)
    }

    /// Builds the publication payload for a hidden root without consulting any
    /// globally visible store map. This is the catalog half of the 8D atomic
    /// root publication invariant.
    func buildPendingCatalogComponents(
        root: WorkspaceRootRecord,
        indexes: RootIndexBuffers
    ) -> AuthoritativeCatalogComponents {
        let files = indexes.filesByID.values.sorted(by: Self.searchRootCatalogFilePrecedes)
        let folders = indexes.foldersByID.values.sorted(by: Self.searchCatalogFolderPrecedes)
        let entries = files.map { WorkspaceSearchCatalogEntry(file: $0, root: root) }
        return AuthoritativeCatalogComponents(files: files, folders: folders, entries: entries)
    }

    func buildAuthoritativeSearchCatalogSnapshot(
        rootScope: WorkspaceLookupRootScope,
        generation: UInt64,
        roots: [WorkspaceRootRecord],
        requirement: WorkspaceSearchCatalogAccessRequirement
    ) -> WorkspaceSearchCatalogSnapshot {
        let components = buildAuthoritativeCatalogComponents(roots: roots)
        let diagnostics = WorkspaceCatalogDiagnostics(
            generation: generation,
            rootScope: rootScope,
            rootCount: roots.count,
            folderCount: components.folders.count,
            fileCount: components.files.count
        )
        let rootPathIndexes = requirement.requiresPathIndexes
            ? buildAuthoritativeRootPathIndexes(roots: roots, entries: components.entries)
            : []
        precondition(!requirement.requiresPathIndexes || rootPathIndexes.count == roots.count)
        return WorkspaceSearchCatalogSnapshot(
            generation: generation,
            rootScope: rootScope,
            roots: roots,
            files: components.files,
            entries: components.entries,
            rootPathIndexes: rootPathIndexes,
            diagnostics: diagnostics
        )
    }

    func buildAuthoritativeRootPathIndexes(
        roots: [WorkspaceRootRecord],
        entries: [WorkspaceSearchCatalogEntry]
    ) -> [WorkspaceSearchRootPathIndex] {
        #if DEBUG
            let keyStart = WorkspaceFileSearchDebugTiming.now()
        #endif
        let entriesByRootID = Dictionary(grouping: entries, by: \.rootID)
        #if DEBUG
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordPathIndexKey(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: keyStart,
                    through: WorkspaceFileSearchDebugTiming.now()
                )
            )
            let constructionStart = WorkspaceFileSearchDebugTiming.now()
        #endif
        let indexes: [WorkspaceSearchRootPathIndex] = roots.compactMap { root in
            guard let state = rootStatesByID[root.id] else { return nil }
            let rootEntries = entriesByRootID[root.id] ?? []
            let identity = WorkspaceSearchRootPathIndexIdentity(
                rootID: root.id,
                lifetimeID: state.lifetimeID,
                topologyGeneration: catalogGenerationsByRootID[root.id] ?? 0
            )
            let shadowControl = rootCatalogShardKey(for: root).flatMap {
                rootSeedSearchShadowControl(key: $0, root: root)
            }
            return WorkspaceSearchRootPathIndex(
                identity: identity,
                rootPath: root.standardizedFullPath,
                entries: rootEntries,
                shadowControl: shadowControl
            )
        }
        #if DEBUG
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordPathIndexConstruction(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: constructionStart,
                    through: WorkspaceFileSearchDebugTiming.now()
                )
            )
        #endif
        return indexes
    }

    func composeSearchCatalogSnapshot(
        rootScope: WorkspaceLookupRootScope,
        generation: UInt64,
        roots: [WorkspaceRootRecord],
        shards: [RootCatalogShard],
        requirement: WorkspaceSearchCatalogAccessRequirement
    ) -> WorkspaceSearchCatalogSnapshot {
        let merged: (files: [WorkspaceFileRecord], entries: [WorkspaceSearchCatalogEntry])
        if let shard = shards.first, shards.count == 1 {
            merged = (shard.files, shard.entries)
            #if DEBUG
                rootCatalogShardSingleShardCompositionReuseCount += 1
            #endif
        } else {
            merged = mergeRootCatalogShards(shards)
            #if DEBUG
                rootCatalogShardGenericMergeElementVisitCount += merged.files.count
            #endif
        }
        let diagnostics = WorkspaceCatalogDiagnostics(
            generation: generation,
            rootScope: rootScope,
            rootCount: roots.count,
            folderCount: shards.reduce(0) { $0 + $1.folderCount },
            fileCount: merged.files.count
        )
        let rootPathIndexes: [WorkspaceSearchRootPathIndex] = if requirement.requiresPathIndexes {
            shards.map { shard in
                guard let pathSearchIndex = shard.pathSearchIndex else {
                    preconditionFailure("Indexed catalog composition requires one path index per root")
                }
                return pathSearchIndex
            }
        } else {
            []
        }
        return WorkspaceSearchCatalogSnapshot(
            generation: generation,
            rootScope: rootScope,
            roots: roots,
            files: merged.files,
            entries: merged.entries,
            rootPathIndexes: rootPathIndexes,
            diagnostics: diagnostics,
            generationLease: WorkspaceSearchCatalogGenerationLease(
                retaining: shards.map { $0 as AnyObject }
            )
        )
    }

    func mergeRootCatalogShards(
        _ shards: [RootCatalogShard]
    ) -> (files: [WorkspaceFileRecord], entries: [WorkspaceSearchCatalogEntry]) {
        let totalFileCount = shards.reduce(0) { $0 + $1.files.count }
        var files: [WorkspaceFileRecord] = []
        var entries: [WorkspaceSearchCatalogEntry] = []
        files.reserveCapacity(totalFileCount)
        entries.reserveCapacity(totalFileCount)
        var heap: [RootCatalogMergeCursor] = []
        heap.reserveCapacity(shards.count)

        func cursorPrecedes(_ lhs: RootCatalogMergeCursor, _ rhs: RootCatalogMergeCursor) -> Bool {
            let lhsFile = shards[lhs.shardIndex].files[lhs.elementIndex]
            let rhsFile = shards[rhs.shardIndex].files[rhs.elementIndex]
            if Self.searchCatalogFilePrecedes(lhsFile, rhsFile) { return true }
            if Self.searchCatalogFilePrecedes(rhsFile, lhsFile) { return false }
            if lhs.shardIndex == rhs.shardIndex { return lhs.elementIndex < rhs.elementIndex }
            return lhs.shardIndex < rhs.shardIndex
        }

        func push(_ cursor: RootCatalogMergeCursor) {
            heap.append(cursor)
            var index = heap.count - 1
            while index > 0 {
                let parent = (index - 1) / 2
                guard cursorPrecedes(heap[index], heap[parent]) else { break }
                heap.swapAt(index, parent)
                index = parent
            }
        }

        func pop() -> RootCatalogMergeCursor? {
            guard !heap.isEmpty else { return nil }
            if heap.count == 1 { return heap.removeLast() }
            let first = heap[0]
            heap[0] = heap.removeLast()
            var index = 0
            while true {
                let left = index * 2 + 1
                guard left < heap.count else { break }
                let right = left + 1
                let next = right < heap.count && cursorPrecedes(heap[right], heap[left]) ? right : left
                guard cursorPrecedes(heap[next], heap[index]) else { break }
                heap.swapAt(index, next)
                index = next
            }
            return first
        }

        for shardIndex in shards.indices where !shards[shardIndex].files.isEmpty {
            push(RootCatalogMergeCursor(shardIndex: shardIndex, elementIndex: 0))
        }
        while let cursor = pop() {
            let shard = shards[cursor.shardIndex]
            files.append(shard.files[cursor.elementIndex])
            entries.append(shard.entries[cursor.elementIndex])
            let nextElementIndex = cursor.elementIndex + 1
            if nextElementIndex < shard.files.count {
                push(RootCatalogMergeCursor(shardIndex: cursor.shardIndex, elementIndex: nextElementIndex))
            }
        }
        return (files, entries)
    }

    static func compareUTF8Binary(_ lhs: String, _ rhs: String) -> ComparisonResult {
        // Reuse the contiguous-byte fast path and its non-contiguous fallback.
        // String equality is not a valid shortcut: NFC and NFD can have different bytes.
        if WorkspaceCodemapGraphOrdering.utf8Precedes(lhs, rhs) { return .orderedAscending }
        if WorkspaceCodemapGraphOrdering.utf8Precedes(rhs, lhs) { return .orderedDescending }
        return .orderedSame
    }

    static func searchCatalogFilePrecedes(_ lhs: WorkspaceFileRecord, _ rhs: WorkspaceFileRecord) -> Bool {
        searchCatalogFilePrecedes(
            lhsPath: lhs.standardizedFullPath,
            lhsID: lhs.id,
            rhsPath: rhs.standardizedFullPath,
            rhsID: rhs.id
        )
    }

    static func searchRootCatalogFilePrecedes(
        _ lhs: WorkspaceFileRecord,
        _ rhs: WorkspaceFileRecord
    ) -> Bool {
        searchCatalogFilePrecedes(
            lhsPath: lhs.standardizedRelativePath,
            lhsID: lhs.id,
            rhsPath: rhs.standardizedRelativePath,
            rhsID: rhs.id
        )
    }

    static func searchCatalogEntryPrecedes(
        _ lhs: WorkspaceSearchCatalogEntry,
        _ rhs: WorkspaceSearchCatalogEntry
    ) -> Bool {
        searchCatalogFilePrecedes(
            lhsPath: lhs.standardizedFullPath,
            lhsID: lhs.id,
            rhsPath: rhs.standardizedFullPath,
            rhsID: rhs.id
        )
    }

    static func searchCatalogFilePrecedes(
        lhsPath: String,
        lhsID: UUID,
        rhsPath: String,
        rhsID: UUID
    ) -> Bool {
        switch compareUTF8Binary(lhsPath, rhsPath) {
        case .orderedAscending:
            true
        case .orderedDescending:
            false
        case .orderedSame:
            compareUTF8Binary(lhsID.uuidString, rhsID.uuidString) == .orderedAscending
        }
    }

    static func searchCatalogFolderPrecedes(_ lhs: WorkspaceFolderRecord, _ rhs: WorkspaceFolderRecord) -> Bool {
        if lhs.standardizedFullPath == rhs.standardizedFullPath {
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return lhs.standardizedFullPath < rhs.standardizedFullPath
    }

    #if DEBUG
        func recordRootCatalogShardShadowComparison(matched: Bool, byteCount: Int) {
            rootCatalogShardShadowComparisonCount += 1
            rootCatalogShardLastShadowByteCount = byteCount
            if !matched {
                rootCatalogShardShadowMismatchCount += 1
            }
        }

        func catalogShadowBytes(_ snapshot: WorkspaceSearchCatalogSnapshot) -> Data {
            let null = NSNull()
            let roots: [[String: Any]] = snapshot.roots.map { root in
                [
                    "id": root.id.uuidString,
                    "name": root.name,
                    "full_path": root.fullPath,
                    "standardized_full_path": root.standardizedFullPath,
                    "is_system_root": root.isSystemRoot,
                    "kind": Self.rootKindDiagnosticLabel(root.kind)
                ]
            }
            let files: [[String: Any]] = snapshot.files.map { file in
                [
                    "id": file.id.uuidString,
                    "root_id": file.rootID.uuidString,
                    "name": file.name,
                    "relative_path": file.relativePath,
                    "standardized_relative_path": file.standardizedRelativePath,
                    "full_path": file.fullPath,
                    "standardized_full_path": file.standardizedFullPath,
                    "parent_folder_id": file.parentFolderID.map { $0.uuidString as Any } ?? null,
                    "modification_date_bits": file.modificationDate.map {
                        String($0.timeIntervalSinceReferenceDate.bitPattern) as Any
                    } ?? null
                ]
            }
            let entries: [[String: Any]] = snapshot.entries.map { entry in
                [
                    "id": entry.id.uuidString,
                    "root_id": entry.rootID.uuidString,
                    "root_path": entry.rootPath,
                    "root_name": entry.rootName,
                    "name": entry.name,
                    "relative_path": entry.relativePath,
                    "standardized_relative_path": entry.standardizedRelativePath,
                    "full_path": entry.fullPath,
                    "standardized_full_path": entry.standardizedFullPath,
                    "display_path": entry.displayPath
                ]
            }
            let object: [String: Any] = [
                "generation": String(snapshot.generation),
                "root_scope": Self.scopeDiagnosticLabel(snapshot.rootScope),
                "roots": roots,
                "files": files,
                "entries": entries,
                "diagnostics": [
                    "generation": String(snapshot.diagnostics.generation),
                    "root_scope": Self.scopeDiagnosticLabel(snapshot.diagnostics.rootScope),
                    "root_count": snapshot.diagnostics.rootCount,
                    "folder_count": snapshot.diagnostics.folderCount,
                    "file_count": snapshot.diagnostics.fileCount,
                    "total_item_count": snapshot.diagnostics.totalItemCount
                ]
            ]
            return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
    #endif

    func directFolderChildren(
        rootID: UUID,
        relativePath: String = ""
    ) -> WorkspaceDirectFolderChildrenSnapshot? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let key = StandardizedPath.relative(relativePath)
        guard let folderID = state.folderIDsByRelativePath[key] else { return nil }
        return directFolderChildren(folderID: folderID)
    }

    func directFolderChildren(folderID: UUID) -> WorkspaceDirectFolderChildrenSnapshot? {
        guard isDiscoverableFolderID(folderID),
              let folder = foldersByID[folderID],
              let state = rootStatesByID[folder.rootID]
        else { return nil }
        let childFolders = (state.childFolderIDsByFolderID[folderID] ?? [])
            .filter(isDiscoverableFolderID)
            .compactMap { foldersByID[$0] }
            .sorted(by: compareDirectChildFolders)
        let childFiles = (state.childFileIDsByFolderID[folderID] ?? [])
            .filter(isDiscoverableFileID)
            .compactMap { filesByID[$0] }
            .sorted(by: compareDirectChildFiles)
        return WorkspaceDirectFolderChildrenSnapshot(
            generation: scopedSnapshotGeneration(scope: .allLoaded),
            root: state.root,
            folder: folder,
            childFolders: childFolders,
            childFiles: childFiles
        )
    }

    func compareDirectChildFolders(_ lhs: WorkspaceFolderRecord, _ rhs: WorkspaceFolderRecord) -> Bool {
        if lhs.name != rhs.name {
            return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8)
        }
        if lhs.standardizedRelativePath != rhs.standardizedRelativePath {
            return lhs.standardizedRelativePath.utf8.lexicographicallyPrecedes(rhs.standardizedRelativePath.utf8)
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    func compareDirectChildFiles(_ lhs: WorkspaceFileRecord, _ rhs: WorkspaceFileRecord) -> Bool {
        if lhs.name != rhs.name {
            return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8)
        }
        if lhs.standardizedRelativePath != rhs.standardizedRelativePath {
            return lhs.standardizedRelativePath.utf8.lexicographicallyPrecedes(rhs.standardizedRelativePath.utf8)
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    @discardableResult
    package func warmPathLookupIndexes(rootScope: WorkspaceLookupRootScope = .visibleWorkspace) async -> UInt64 {
        while true {
            let staticData = buildStaticSnapshot(scope: rootScope)
            let warmedGeneration = await pathMatchWorker.prepare(staticData: staticData)
            let currentGeneration = scopedSnapshotGeneration(scope: rootScope)
            if warmedGeneration == currentGeneration || Task.isCancelled {
                return warmedGeneration
            }
        }
    }

    /// Awaits callback payloads accepted before the captured cut through canonical store application.
    ///
    /// FSEvents not yet delivered by macOS remain outside this contract. Later accepted callbacks
    /// may join the same actor-visible batch or overflow sentinel, so the captured watcher cut is a
    /// lower bound rather than a strict exclusion boundary. Synthetic publications are ordered with
    /// watcher publications and included in the downstream service-publication cut, but they do not
    /// advance watcher-accepted watermarks.
    package func awaitAppliedIngressForAllRoots() async -> [WorkspaceIngressBarrierSample] {
        await awaitAppliedIngress(rootIDs: rootLoadOrder)
    }

    /// Awaits freshness only for roots represented by `rootScope`.
    /// Concurrent requests for the same root share a watermark-keyed flight when the
    /// existing flight covers both the callback-accepted and publisher-accepted cuts.
    package func awaitAppliedIngress(rootScope: WorkspaceLookupRootScope) async -> [WorkspaceIngressBarrierSample] {
        await awaitAppliedIngress(rootIDs: rootsForPathLookup(scope: rootScope).map(\.id))
    }

    package func awaitAppliedIngress(rootRefs: [WorkspaceRootRef]) async -> [WorkspaceIngressBarrierSample] {
        await awaitAppliedIngress(rootIDs: rootRefs.map(\.id))
    }

    func contentSearchFreshnessPolicy(
        rootScope: WorkspaceLookupRootScope,
        appliedIngressSamples: [WorkspaceIngressBarrierSample]
    ) async -> FileContentFreshnessPolicy {
        await contentSearchFreshnessPolicy(
            rootRefs: rootRefs(scope: rootScope),
            appliedIngressSamples: appliedIngressSamples
        )
    }

    func contentSearchFreshnessPolicy(
        rootRefs: [WorkspaceRootRef],
        appliedIngressSamples: [WorkspaceIngressBarrierSample]
    ) async -> FileContentFreshnessPolicy {
        guard !rootRefs.isEmpty,
              appliedIngressSamples.count == rootRefs.count
        else {
            return .validateDiskMetadata
        }
        let samplesByRootID = Dictionary(uniqueKeysWithValues: appliedIngressSamples.map { ($0.rootID, $0) })
        for root in rootRefs {
            guard let state = rootStatesByID[root.id],
                  let sample = samplesByRootID[root.id],
                  await state.service.canUseCachedSearchContent(
                      afterAppliedWatcherWatermark: sample.appliedWatcherWatermark
                  ),
                  publisherIngressCoordinator.appliedSnapshot(rootID: root.id)
                  .acceptedServicePublicationSequence <= sample.appliedServicePublicationSequence
            else {
                return .validateDiskMetadata
            }
        }
        return .cachedMetadata
    }

    /// Resolves the narrowest safe workspace freshness scope for an explicit request.
    /// Absolute paths await only their containing loaded root. Absolute paths outside all
    /// loaded roots (including always-readable support files) do not pay a workspace barrier.
    /// Relative and alias-shaped paths await the caller's fallback scope because resolution
    /// may depend on more than one candidate root.
    package func awaitAppliedIngressForExplicitRequest(
        userPath: String,
        fallbackScope: WorkspaceLookupRootScope
    ) async -> [WorkspaceIngressBarrierSample] {
        await awaitAppliedIngressForExplicitRequest(
            userPath: userPath,
            fallbackRootRefs: rootRefs(scope: fallbackScope)
        )
    }

    package func awaitAppliedIngressForExplicitRequest(
        userPath: String,
        fallbackRootRefs: [WorkspaceRootRef]
    ) async -> [WorkspaceIngressBarrierSample] {
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        guard standardized.hasPrefix("/") else {
            return await awaitAppliedIngress(rootIDs: fallbackRootRefs.map(\.id))
        }
        let containingRootID = fallbackRootRefs
            .filter { StandardizedPath.isDescendant(standardized, of: $0.standardizedFullPath) }
            .max { $0.standardizedFullPath.count < $1.standardizedFullPath.count }?
            .id
        guard let containingRootID else { return [] }
        return await awaitAppliedIngress(rootIDs: [containingRootID])
    }

    package func awaitAppliedIngressForExplicitRequest(
        userPath: String,
        fallbackScope: WorkspaceLookupRootScope,
        timeout: Duration
    ) async throws -> [WorkspaceIngressBarrierSample] {
        try await awaitAppliedIngressForExplicitRequest(
            userPath: userPath,
            fallbackRootRefs: rootRefs(scope: fallbackScope),
            timeout: timeout
        )
    }

    package func awaitAppliedIngressForExplicitRequest(
        userPath: String,
        fallbackRootRefs: [WorkspaceRootRef],
        timeout: Duration
    ) async throws -> [WorkspaceIngressBarrierSample] {
        try await awaitAppliedIngressWithTimeout(timeout) { [self] in
            await awaitAppliedIngressForExplicitRequest(
                userPath: userPath,
                fallbackRootRefs: fallbackRootRefs
            )
        }
    }

    package func awaitAppliedIngressForExplicitRequest(
        _ input: WorkspaceExactFileInput,
        namespace: WorkspaceExactFileNamespace,
        timeout: Duration
    ) async throws -> [WorkspaceIngressBarrierSample] {
        let rootIDs: [UUID] = switch input {
        case let .absolute(path):
            exactAbsoluteTarget(path, namespace: namespace).map { [$0.binding.lookupRoot.id] } ?? []
        case let .explicitRoot(alias, _):
            switch exactAliasBinding(alias: alias, namespace: namespace) {
            case let .success(binding): [binding.lookupRoot.id]
            case .failure: []
            }
        case .relative:
            namespace.lookupRoots.map(\.id)
        }
        return try await awaitAppliedIngressWithTimeout(timeout) { [self] in
            await awaitAppliedIngress(rootIDs: rootIDs)
        }
    }

    /// Awaits one shared freshness barrier for every path participating in a single mutation.
    /// Root IDs are deduplicated before waiting, so a move never spends the preflight timeout
    /// once for its source and again for its destination.
    package func awaitAppliedIngressForExplicitRequests(
        userPaths: [String],
        fallbackScope: WorkspaceLookupRootScope,
        timeout: Duration
    ) async throws -> [WorkspaceIngressBarrierSample] {
        let fallbackRootRefs = rootRefs(scope: fallbackScope)
        let rootIDs = userPaths.flatMap { userPath in
            explicitRequestIngressRootIDs(
                userPath: userPath,
                fallbackRootRefs: fallbackRootRefs
            )
        }
        return try await awaitAppliedIngressWithTimeout(timeout) { [self] in
            await awaitAppliedIngress(rootIDs: rootIDs)
        }
    }

    func explicitRequestIngressRootIDs(
        userPath: String,
        fallbackRootRefs: [WorkspaceRootRef]
    ) -> [UUID] {
        let trimmed = userPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        guard standardized.hasPrefix("/") else {
            return fallbackRootRefs.map(\.id)
        }
        let containingRootID = fallbackRootRefs
            .filter { StandardizedPath.isDescendant(standardized, of: $0.standardizedFullPath) }
            .max { $0.standardizedFullPath.count < $1.standardizedFullPath.count }?
            .id
        return containingRootID.map { [$0] } ?? []
    }

    func awaitAppliedIngressWithTimeout(
        _ timeout: Duration,
        operation: @escaping @Sendable () async -> [WorkspaceIngressBarrierSample]
    ) async throws -> [WorkspaceIngressBarrierSample] {
        let race = AppliedIngressTimeoutRace()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation: continuation)
                let operationTask = Task {
                    let samples = await operation()
                    race.resolve(.success(samples))
                }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    race.resolve(.failure(WorkspaceAppliedIngressWaitError.timedOut))
                }
                race.install(operationTask: operationTask, timeoutTask: timeoutTask)
            }
        } onCancel: {
            race.resolve(.failure(CancellationError()))
        }
    }

    func awaitAppliedIngress(rootIDs: [UUID]) async -> [WorkspaceIngressBarrierSample] {
        let orderedRootIDs = rootIDs.reduce(into: [UUID]()) { result, rootID in
            guard rootStatesByID[rootID] != nil, !result.contains(rootID) else { return }
            result.append(rootID)
        }
        guard !orderedRootIDs.isEmpty else { return [] }

        let targetsByRootID = Dictionary(uniqueKeysWithValues: orderedRootIDs.compactMap { rootID in
            rootStatesByID[rootID].map { state in
                (
                    rootID,
                    ScopedIngressBarrierTarget(
                        watcherAcceptedWatermark: state.service.captureAcceptedWatcherWatermark(),
                        acceptedServicePublicationSequence: publisherIngressCoordinator.appliedSnapshot(rootID: rootID)
                            .acceptedServicePublicationSequence
                    )
                )
            }
        })

        #if DEBUG
            if let appliedIngressDidCaptureWatermarksHandler {
                await appliedIngressDidCaptureWatermarksHandler(targetsByRootID.mapValues { $0.watcherAcceptedWatermark.rawValue })
            }
        #endif

        var samplesByIndex: [Int: WorkspaceIngressBarrierSample] = [:]
        for chunkStart in stride(from: 0, to: orderedRootIDs.count, by: Self.maxConcurrentScopedIngressBarriers) {
            guard !Task.isCancelled else { break }
            let chunkEnd = min(chunkStart + Self.maxConcurrentScopedIngressBarriers, orderedRootIDs.count)
            await withTaskGroup(of: (Int, WorkspaceIngressBarrierSample?).self) { group in
                for index in chunkStart ..< chunkEnd {
                    let rootID = orderedRootIDs[index]
                    guard let target = targetsByRootID[rootID] else { continue }
                    group.addTask { [weak self] in
                        guard !Task.isCancelled, let self else { return (index, nil) }
                        guard await (try? requirePublishedSeededAuthorityFresh(rootID: rootID)) != nil else {
                            return (index, nil)
                        }
                        let sample = await awaitAppliedIngress(rootID: rootID, target: target)
                        guard await (try? requirePublishedSeededAuthorityFresh(rootID: rootID)) != nil else {
                            return (index, nil)
                        }
                        return (index, sample)
                    }
                }
                for await (index, sample) in group {
                    if let sample { samplesByIndex[index] = sample }
                }
            }
        }
        return samplesByIndex.keys.sorted().compactMap { samplesByIndex[$0] }
    }

    func awaitAppliedIngress(
        rootID: UUID,
        target: ScopedIngressBarrierTarget
    ) async -> WorkspaceIngressBarrierSample? {
        guard !Task.isCancelled, let state = rootStatesByID[rootID] else { return nil }
        if completedScopedIngressBarrierCutsByRootID[rootID] != nil {
            let applied = publisherIngressCoordinator.appliedSnapshot(rootID: rootID)
            if applied.appliedWatcherWatermark >= target.watcherAcceptedWatermark,
               applied.appliedServicePublicationSequence >= target.acceptedServicePublicationSequence
            {
                #if DEBUG
                    scopedIngressBarrierNoopCountsByRootID[rootID, default: 0] += 1
                #endif
                return WorkspaceIngressBarrierSample(
                    rootID: rootID,
                    rootPath: state.root.standardizedFullPath,
                    pendingRawEventCountBeforeFlush: 0,
                    acceptedWatcherWatermark: target.watcherAcceptedWatermark.rawValue,
                    publishedServicePublicationSequence: target.acceptedServicePublicationSequence,
                    appliedServicePublicationSequence: applied.appliedServicePublicationSequence,
                    appliedWatcherWatermark: applied.appliedWatcherWatermark.rawValue
                )
            }
        }
        let flightState = scopedIngressBarrierFlightStatesByRootID[rootID]
            ?? ScopedIngressBarrierRootFlightState()

        if let active = flightState.active, active.target.covers(target) {
            #if DEBUG
                scopedIngressBarrierJoinCountsByRootID[rootID, default: 0] += 1
            #endif
            guard let output = await active.join.value() else { return nil }
            return scopedIngressBarrierSample(from: output)
        }

        if let pending = flightState.pending, pending.target.covers(target) {
            #if DEBUG
                scopedIngressBarrierJoinCountsByRootID[rootID, default: 0] += 1
                scopedIngressBarrierCoalescedSuccessorCountsByRootID[rootID, default: 0] += 1
            #endif
            guard let output = await pending.join.value() else { return nil }
            return scopedIngressBarrierSample(from: output)
        }

        if let pending = flightState.pending {
            pending.target = pending.target.merging(target)
            #if DEBUG
                scopedIngressBarrierJoinCountsByRootID[rootID, default: 0] += 1
                scopedIngressBarrierCoalescedSuccessorCountsByRootID[rootID, default: 0] += 1
            #endif
            guard let output = await pending.join.value() else { return nil }
            return scopedIngressBarrierSample(from: output)
        }

        if flightState.active != nil {
            let join = ScopedIngressBarrierJoin()
            #if DEBUG
                let enqueuedAtNanoseconds = debugNowNanoseconds()
                scopedIngressBarrierSuccessorCountsByRootID[rootID, default: 0] += 1
            #else
                let enqueuedAtNanoseconds: UInt64 = 0
            #endif
            flightState.pending = ScopedIngressBarrierPendingFlight(
                target: target,
                join: join,
                enqueuedAtNanoseconds: enqueuedAtNanoseconds
            )
            scopedIngressBarrierFlightStatesByRootID[rootID] = flightState
            guard let output = await join.value() else { return nil }
            return scopedIngressBarrierSample(from: output)
        }

        let join = ScopedIngressBarrierJoin()
        launchScopedIngressBarrier(
            rootID: rootID,
            target: target,
            join: join,
            flightState: flightState
        )
        guard let output = await join.value() else { return nil }
        return scopedIngressBarrierSample(from: output)
    }

    func launchScopedIngressBarrier(
        rootID: UUID,
        target: ScopedIngressBarrierTarget,
        join: ScopedIngressBarrierJoin,
        flightState: ScopedIngressBarrierRootFlightState
    ) {
        guard let state = rootStatesByID[rootID] else {
            join.complete(with: nil)
            return
        }
        nextScopedIngressBarrierToken &+= 1
        let token = nextScopedIngressBarrierToken
        let publisherIngressCoordinator = publisherIngressCoordinator
        let root = state.root
        let service = state.service
        #if DEBUG
            scopedIngressBarrierLaunchCountsByRootID[rootID, default: 0] += 1
            let barrierCompletionNowNanoseconds = debugNowNanoseconds
            let barrierStartedAtNanoseconds = barrierCompletionNowNanoseconds()
            let scopedIngressBarrierWillFlushHandler = scopedIngressBarrierWillFlushHandler
            let publisherIngressWillWaitHandler = publisherIngressWillWaitHandler
        #else
            let barrierStartedAtNanoseconds: UInt64 = 0
        #endif
        #if DEBUG || EDIT_FLOW_PERF
            let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        #else
            let lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil
        #endif
        let flight = ScopedIngressBarrierFlight(
            token: token,
            target: target,
            join: join,
            startedAtNanoseconds: barrierStartedAtNanoseconds
        )
        flightState.active = flight
        scopedIngressBarrierFlightStatesByRootID[rootID] = flightState
        flight.task = Task { [weak self] in
            #if DEBUG
                if let scopedIngressBarrierWillFlushHandler {
                    await scopedIngressBarrierWillFlushHandler(rootID)
                }
            #endif
            guard !Task.isCancelled else {
                if let self {
                    await finishScopedIngressBarrier(
                        rootID: rootID,
                        token: token,
                        target: target,
                        output: nil,
                        startedAtNanoseconds: barrierStartedAtNanoseconds,
                        join: join
                    )
                } else {
                    join.complete(with: nil)
                }
                return
            }
            #if DEBUG
                let pendingCount = await service.pendingRawEventCountForDiagnostics()
            #else
                let pendingCount = 0
            #endif
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceIngress.rootFlushBegan,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    pendingRawEventCount: pendingCount,
                    rootToken: service.diagnosticRootToken.uuidString,
                    ingressSequence: target.watcherAcceptedWatermark.rawValue
                )
            )
            #if DEBUG
                if target.acceptedServicePublicationSequence > publisherIngressCoordinator.appliedSnapshot(rootID: rootID).appliedServicePublicationSequence,
                   let publisherIngressWillWaitHandler
                {
                    await publisherIngressWillWaitHandler([rootID])
                }
            #endif
            guard !Task.isCancelled else {
                if let self {
                    await finishScopedIngressBarrier(
                        rootID: rootID,
                        token: token,
                        target: target,
                        output: nil,
                        startedAtNanoseconds: barrierStartedAtNanoseconds,
                        join: join
                    )
                } else {
                    join.complete(with: nil)
                }
                return
            }
            await publisherIngressCoordinator.waitUntilApplied(
                rootID: rootID,
                servicePublicationSequence: target.acceptedServicePublicationSequence
            )
            guard !Task.isCancelled else {
                if let self {
                    await finishScopedIngressBarrier(
                        rootID: rootID,
                        token: token,
                        target: target,
                        output: nil,
                        startedAtNanoseconds: barrierStartedAtNanoseconds,
                        join: join
                    )
                } else {
                    join.complete(with: nil)
                }
                return
            }
            let publishedSequence = await service.flushPendingEventsNow(
                throughAcceptedWatcherWatermark: target.watcherAcceptedWatermark
            )
            guard !Task.isCancelled else {
                if let self {
                    await finishScopedIngressBarrier(
                        rootID: rootID,
                        token: token,
                        target: target,
                        output: nil,
                        startedAtNanoseconds: barrierStartedAtNanoseconds,
                        join: join
                    )
                } else {
                    join.complete(with: nil)
                }
                return
            }
            let acceptedDownstreamCut = publisherIngressCoordinator.appliedSnapshot(rootID: rootID)
                .acceptedServicePublicationSequence
            await publisherIngressCoordinator.waitUntilApplied(
                rootID: rootID,
                servicePublicationSequence: max(target.acceptedServicePublicationSequence, acceptedDownstreamCut)
            )
            guard !Task.isCancelled else {
                if let self {
                    await finishScopedIngressBarrier(
                        rootID: rootID,
                        token: token,
                        target: target,
                        output: nil,
                        startedAtNanoseconds: barrierStartedAtNanoseconds,
                        join: join
                    )
                } else {
                    join.complete(with: nil)
                }
                return
            }
            let applied = publisherIngressCoordinator.appliedSnapshot(rootID: rootID)
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceIngress.rootFlushEnded,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    pendingRawEventCount: pendingCount,
                    rootToken: service.diagnosticRootToken.uuidString,
                    ingressSequence: applied.appliedWatcherWatermark.rawValue,
                    barrierSequence: applied.appliedServicePublicationSequence
                )
            )
            let sample = WorkspaceIngressBarrierSample(
                rootID: rootID,
                rootPath: root.standardizedFullPath,
                pendingRawEventCountBeforeFlush: pendingCount,
                acceptedWatcherWatermark: target.watcherAcceptedWatermark.rawValue,
                publishedServicePublicationSequence: publishedSequence,
                appliedServicePublicationSequence: applied.appliedServicePublicationSequence,
                appliedWatcherWatermark: applied.appliedWatcherWatermark.rawValue
            )
            #if DEBUG
                let output = ScopedIngressBarrierTaskOutput(
                    sample: sample,
                    completedAtNanoseconds: barrierCompletionNowNanoseconds()
                )
            #else
                let output = sample
            #endif
            if let self {
                await finishScopedIngressBarrier(
                    rootID: rootID,
                    token: token,
                    target: target,
                    output: output,
                    startedAtNanoseconds: barrierStartedAtNanoseconds,
                    join: join
                )
            } else {
                join.complete(with: output)
            }
        }
    }

    func finishScopedIngressBarrier(
        rootID: UUID,
        token: UInt64,
        target: ScopedIngressBarrierTarget,
        output: ScopedIngressBarrierTaskOutput?,
        startedAtNanoseconds: UInt64,
        join: ScopedIngressBarrierJoin
    ) {
        guard let flightState = scopedIngressBarrierFlightStatesByRootID[rootID],
              flightState.active?.token == token
        else {
            join.complete(with: output)
            return
        }
        flightState.active = nil
        if let output {
            completedScopedIngressBarrierCutsByRootID[rootID] = ScopedIngressBarrierCompletedCut(
                target: target,
                sample: scopedIngressBarrierSample(from: output)
            )
        }
        #if DEBUG
            if let output {
                recordScopedIngressBarrierCompletion(
                    rootID: rootID,
                    token: token,
                    target: target,
                    sample: output.sample,
                    startedAtNanoseconds: startedAtNanoseconds,
                    completedAtNanoseconds: output.completedAtNanoseconds
                )
            }
        #endif

        if let output, let pending = flightState.pending {
            flightState.pending = nil
            launchScopedIngressBarrier(
                rootID: rootID,
                target: pending.target,
                join: pending.join,
                flightState: flightState
            )
            join.complete(with: output)
            return
        }

        let pending = flightState.pending
        flightState.pending = nil
        scopedIngressBarrierFlightStatesByRootID.removeValue(forKey: rootID)
        if output == nil {
            pending?.join.complete(with: nil)
        }
        join.complete(with: output)
    }

    func scopedIngressBarrierSample(
        from output: ScopedIngressBarrierTaskOutput
    ) -> WorkspaceIngressBarrierSample {
        #if DEBUG
            output.sample
        #else
            output
        #endif
    }

    /// Compatibility wrapper for callers that still consume the original diagnostic shape.
    func flushPendingServiceEventsForAllRoots() async -> [(rootPath: String, pendingRawEventCountBeforeFlush: Int)] {
        await awaitAppliedIngressForAllRoots().map { sample in
            (sample.rootPath, sample.pendingRawEventCountBeforeFlush)
        }
    }

    // MARK: - Deferred replay buffer ownership

    package func updateDeferredReplayRoutingState(
        isWindowFocused: Bool,
        isReplayActive: Bool,
        routingVersion: UInt64
    ) async {
        await deferredReplayBuffer.updateRoutingState(
            isWindowFocused: isWindowFocused,
            isReplayActive: isReplayActive,
            routingVersion: routingVersion
        )
    }

    package func updateDeferredReplayImmediateChunkSizeOverride(_ chunkSize: Int?) async {
        await deferredReplayBuffer.updateImmediateReplayChunkSizeOverride(chunkSize)
    }

    package func registerDeferredReplayRootGeneration(_ generation: UInt64, forRootKey rootKey: String) async {
        await deferredReplayBuffer.registerActiveRootGeneration(generation, forRootKey: rootKey)
    }

    package func unregisterDeferredReplayRootGeneration(forRootKey rootKey: String) async {
        await deferredReplayBuffer.unregisterActiveRootGeneration(forRootKey: rootKey)
    }

    package func ingestDeferredReplayLiveDeltas(
        _ deltas: [FileSystemDelta],
        forRootKey rootKey: String,
        rootGeneration: UInt64
    ) async -> DeferredReplayIngressResult {
        await deferredReplayBuffer.ingestLiveDeltas(deltas, forRootKey: rootKey, rootGeneration: rootGeneration)
    }

    package func ingestDeferredReplayLiveDeltas(
        _ deltas: [FileSystemDelta],
        forRootKey rootKey: String
    ) async -> DeferredReplayIngressResult {
        await deferredReplayBuffer.ingestLiveDeltas(deltas, forRootKey: rootKey)
    }

    package func finishDeferredReplayPreparedImmediateIngress(_ immediateReplay: PreparedImmediateReplay) async {
        await deferredReplayBuffer.finishPreparedImmediateIngress(immediateReplay)
    }

    package func enqueueDeferredReplayDeltas(
        _ deltas: [FileSystemDelta],
        forRootKey rootKey: String
    ) async -> DeferredReplayIngressResult {
        await deferredReplayBuffer.enqueueDeferredDeltas(deltas, forRootKey: rootKey)
    }

    package func drainDeferredReplayPreparedBatches(
        preferredRootOrder: [String],
        chunkSize: Int
    ) async -> [PreparedFileSystemReplayBatch] {
        await deferredReplayBuffer.drainPreparedBatches(
            preferredRootOrder: preferredRootOrder,
            chunkSize: chunkSize
        )
    }

    package func clearDeferredReplayRoot(_ rootKey: String) async {
        await deferredReplayBuffer.clearRoot(rootKey)
    }

    package func clearDeferredReplayBuffer() async {
        await deferredReplayBuffer.clearAll()
    }

    package func hasDeferredReplayPendingWork() async -> Bool {
        await deferredReplayBuffer.hasPendingWork()
    }

    package func pendingDeferredReplayDeltaCount(forRootKey rootKey: String) async -> Int {
        await deferredReplayBuffer.pendingDeltaCount(forRootKey: rootKey)
    }

    package func deferredReplayPendingWorkSnapshot() async -> DeferredReplayPendingWorkSnapshot {
        await deferredReplayBuffer.pendingWorkSnapshot()
    }

    #if DEBUG
        package func deferredReplayDiagnosticsSnapshot() async -> DeferredReplayBufferDiagnostics {
            await deferredReplayBuffer.diagnosticsSnapshot()
        }

        func gitignorePolicyIdentityForTesting(rootID: UUID) -> WorkspaceGitignorePolicyIdentity? {
            guard let root = rootStatesByID[rootID]?.root else { return nil }
            return rootLoadConfigurationsByPath[root.standardizedFullPath]?.gitignorePolicyIdentity
        }
    #endif

    @discardableResult
    func ensureCatalogActorRegistration(for state: RootState) async -> CatalogSnapshot {
        if let existing = await catalogActor.latestSnapshot(forRootID: state.root.id),
           existing.rootLifetimeID == state.lifetimeID
        {
            if let current = rootStatesByID[state.root.id],
               current.lifetimeID == state.lifetimeID,
               appliedCatalogSnapshotGenerationsByRootID[state.root.id]?.lifetimeID != state.lifetimeID
            {
                appliedCatalogSnapshotGenerationsByRootID[state.root.id] = (
                    lifetimeID: state.lifetimeID,
                    generation: existing.generation
                )
            }
            return existing
        }
        let configuration = await state.service.watcherConfigurationForRootRecovery()
        let ignoreSettings = CatalogIgnoreSettings(
            respectRepoIgnore: configuration.respectRepoIgnore,
            respectCursorignore: configuration.respectCursorignore,
            skipSymlinks: configuration.skipSymlinks,
            enableHierarchicalIgnores: configuration.enableHierarchicalIgnores
        )
        let currentState = rootStatesByID[state.root.id].flatMap {
            $0.lifetimeID == state.lifetimeID ? $0 : nil
        } ?? state
        let folderPaths = Set(
            currentState.folderIDsByRelativePath.compactMap { relativePath, folderID -> String? in
                isDiscoverableFolderID(folderID) ? relativePath : nil
            }
        )
        let filePaths = Set(
            currentState.fileIDsByRelativePath.compactMap { relativePath, fileID -> String? in
                isDiscoverableFileID(fileID) ? relativePath : nil
            }
        )
        let snapshot = await catalogActor.registerRoot(
            root: currentState.root,
            lifetimeID: currentState.lifetimeID,
            service: currentState.service,
            ignoreSettings: ignoreSettings,
            folderPaths: folderPaths,
            filePaths: filePaths
        )
        if let liveState = rootStatesByID[currentState.root.id],
           liveState.lifetimeID == currentState.lifetimeID
        {
            let existingApplied = appliedCatalogSnapshotGenerationsByRootID[currentState.root.id]
            if existingApplied?.lifetimeID != currentState.lifetimeID ||
                (existingApplied?.generation ?? 0) < snapshot.generation
            {
                appliedCatalogSnapshotGenerationsByRootID[currentState.root.id] = (
                    lifetimeID: currentState.lifetimeID,
                    generation: snapshot.generation
                )
            }
        }
        return snapshot
    }

    /// Consumes an immutable `CatalogSnapshot` produced by `WorkspaceCatalogActor`.
    /// Rejects snapshots whose root lifetime no longer matches or whose generation has been
    /// superseded by a newer applied snapshot.
    @discardableResult
    package func consumeCatalogSnapshot(_ snapshot: CatalogSnapshot) async -> Bool {
        guard let state = rootStatesByID[snapshot.rootID],
              state.lifetimeID == snapshot.rootLifetimeID
        else {
            #if DEBUG
                rejectedStaleCatalogSnapshotCountForTesting += 1
            #endif
            return false
        }
        if let applied = appliedCatalogSnapshotGenerationsByRootID[snapshot.rootID],
           applied.lifetimeID == snapshot.rootLifetimeID,
           snapshot.generation <= applied.generation
        {
            #if DEBUG
                rejectedStaleCatalogSnapshotCountForTesting += 1
            #endif
            return false
        }
        appliedCatalogSnapshotGenerationsByRootID[snapshot.rootID] = (
            lifetimeID: snapshot.rootLifetimeID,
            generation: snapshot.generation
        )
        if snapshot.source != .ignoreSettingsRefresh,
           !snapshot.deltas.isEmpty || snapshot.requiresFullResync
        {
            await handleObservedFileSystemDeltas(
                snapshot.deltas,
                root: state.root,
                expectedLifetimeID: snapshot.rootLifetimeID,
                requiresFullResync: snapshot.requiresFullResync
            )
        }
        return true
    }

    /// Enqueues raw file-system deltas into `WorkspaceCatalogActor`'s trailing-edge debouncer.
    @discardableResult
    package func enqueueCatalogFileSystemEvents(
        _ deltas: [FileSystemDelta],
        forRootID rootID: UUID,
        requiresFullResync: Bool = false
    ) async -> UInt64? {
        guard let state = rootStatesByID[rootID] else { return nil }
        _ = await ensureCatalogActorRegistration(for: state)
        guard let currentState = rootStatesByID[rootID],
              currentState.lifetimeID == state.lifetimeID
        else { return nil }
        return await catalogActor.enqueueFileSystemEvents(
            deltas,
            forRootID: rootID,
            expectedLifetimeID: currentState.lifetimeID,
            requiresFullResync: requiresFullResync
        )
    }

    /// Flushes any debounced FSEvents for a root and consumes the resulting `CatalogSnapshot`.
    @discardableResult
    package func flushDebouncedCatalogEvents(forRootID rootID: UUID) async -> CatalogSnapshot? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let snapshot = await catalogActor.flushDebouncedEvents(
            forRootID: rootID,
            expectedLifetimeID: state.lifetimeID
        )
        if let snapshot {
            _ = await consumeCatalogSnapshot(snapshot)
        }
        return snapshot
    }

    package func refreshFileSystemSettings(
        rootID: UUID,
        respectRepoIgnore: Bool,
        respectCursorignore: Bool,
        skipSymlinks: Bool,
        enableHierarchicalIgnores: Bool
    ) async throws -> Bool {
        let state = try state(for: rootID)
        _ = await ensureCatalogActorRegistration(for: state)
        let settings = CatalogIgnoreSettings(
            respectRepoIgnore: respectRepoIgnore,
            respectCursorignore: respectCursorignore,
            skipSymlinks: skipSymlinks,
            enableHierarchicalIgnores: enableHierarchicalIgnores
        )
        let result = try await catalogActor.refreshIgnoreSettings(
            rootID: rootID,
            expectedLifetimeID: state.lifetimeID,
            settings: settings,
            priority: .demand
        )
        if let snapshot = result.snapshot {
            _ = await consumeCatalogSnapshot(snapshot)
        }
        return result.ignoreRulesChanged
    }

    @discardableResult
    package func reconcileLoadedRootCatalogWithDisk(rootID: UUID) async -> [FileSystemDelta] {
        await performLoadedRootCatalogReconciliation(rootID: rootID).deltas
    }

    /// Reconciliation outcome for callers that need to know the scan actually succeeded.
    ///
    /// An empty delta list is ambiguous on its own: it is produced both by an unchanged tree and
    /// by a failed enumeration. Recovery from a replaced root binding must not treat the second
    /// case as a completed reconciliation, so success is reported separately.
    struct LoadedRootCatalogReconciliation {
        let succeeded: Bool
        let deltas: [FileSystemDelta]
    }

    func performLoadedRootCatalogReconciliation(
        rootID: UUID
    ) async -> LoadedRootCatalogReconciliation {
        guard let state = rootStatesByID[rootID] else {
            return LoadedRootCatalogReconciliation(succeeded: false, deltas: [])
        }
        let folderPaths = Set(
            state.folderIDsByRelativePath.compactMap { relativePath, folderID -> String? in
                isDiscoverableFolderID(folderID) ? relativePath : nil
            }
        )
        // Nothing discoverable to enumerate is a successful no-op, not a failed scan.
        guard !folderPaths.isEmpty else {
            return LoadedRootCatalogReconciliation(succeeded: true, deltas: [])
        }

        _ = await ensureCatalogActorRegistration(for: state)
        guard let currentState = rootStatesByID[rootID],
              currentState.lifetimeID == state.lifetimeID
        else {
            return LoadedRootCatalogReconciliation(succeeded: false, deltas: [])
        }

        let outcome = await catalogActor.reconcileRootWithDisk(
            rootID: rootID,
            expectedLifetimeID: currentState.lifetimeID,
            folderPathsOverride: folderPaths,
            priority: .demand
        ) { [weak self] batchSnapshot in
            _ = await self?.consumeCatalogSnapshot(batchSnapshot)
        }
        return LoadedRootCatalogReconciliation(
            succeeded: outcome.succeeded,
            deltas: outcome.deltas
        )
    }

    func ensureIndexedFiles(paths: [String]) async -> [String] {
        struct EligibleFile {
            let fullPath: String
            let rootID: UUID
            let rootPath: String
            let relativePath: String
        }

        var eligibleFiles: [EligibleFile] = []
        for rawPath in paths {
            let fullPath = StandardizedPath.absolute(rawPath)
            guard fileIDsByStandardizedFullPath[fullPath] == nil,
                  let root = loadedRoot(containing: fullPath),
                  let service = rootStatesByID[root.id]?.service
            else { continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            let relativePath = relativePath(for: fullPath, rootPath: root.standardizedFullPath)
            guard !relativePath.isEmpty,
                  await service.catalogEligibleRegularFileExists(relativePath: relativePath)
            else { continue }
            #if DEBUG
                if let ensureIndexedFilesEligibilityDidResolveHandler {
                    await ensureIndexedFilesEligibilityDidResolveHandler(root.id, fullPath)
                }
            #endif
            eligibleFiles.append(EligibleFile(
                fullPath: fullPath,
                rootID: root.id,
                rootPath: root.standardizedFullPath,
                relativePath: relativePath
            ))
        }

        var codemapFencesByRootID: [UUID: CodemapRootMutationFenceToken] = [:]
        for rootID in Set(eligibleFiles.map(\.rootID)) {
            if let fence = await beginCodemapRootMutationFence(
                rootID: rootID,
                command: .catalogAdvanced
            ) {
                codemapFencesByRootID[rootID] = fence
            }
        }
        var indexed: [String] = []
        var upsertedFilesByRoot: [UUID: [WorkspaceFileRecord]] = [:]
        defer {
            for (rootID, fence) in codemapFencesByRootID {
                finishCodemapRootMutationFence(
                    fence,
                    didCommitMutation: upsertedFilesByRoot[rootID]?.isEmpty == false
                )
            }
        }
        for eligible in eligibleFiles {
            guard codemapFencesByRootID[eligible.rootID] != nil,
                  fileIDsByStandardizedFullPath[eligible.fullPath] == nil,
                  folderIDsByStandardizedFullPath[eligible.fullPath] == nil,
                  var state = rootStatesByID[eligible.rootID],
                  state.root.id == eligible.rootID,
                  state.root.standardizedFullPath == eligible.rootPath,
                  rootIDsByStandardizedPath[eligible.rootPath] == eligible.rootID,
                  loadedRoot(containing: eligible.fullPath)?.id == eligible.rootID,
                  state.fileIDsByRelativePath[eligible.relativePath] == nil,
                  state.folderIDsByRelativePath[eligible.relativePath] == nil
            else { continue }
            var indexes = RootIndexBuffers()
            let hierarchy = eligible.relativePath.split(separator: "/").count
            indexFiles(
                [FSItemDTO(relativePath: eligible.relativePath, isDirectory: false, hierarchy: hierarchy)],
                root: state.root,
                state: &state,
                indexes: &indexes
            )
            guard !indexes.filesByID.isEmpty else { continue }
            commit(indexes)
            rootStatesByID[eligible.rootID] = state
            indexed.append(eligible.fullPath)
            upsertedFilesByRoot[eligible.rootID, default: []].append(contentsOf: indexes.filesByID.values)
        }
        if !indexed.isEmpty {
            let affectedKinds = Set(upsertedFilesByRoot.keys.compactMap { rootStatesByID[$0]?.root.kind })
            invalidatePathMatchSnapshot(
                affectedRootKinds: affectedKinds,
                reason: .explicitMaterialization,
                affectedRootIDs: Set(upsertedFilesByRoot.keys)
            )
            for (rootID, files) in upsertedFilesByRoot {
                guard let root = rootStatesByID[rootID]?.root else { continue }
                publishAppliedIndexEvent(root: root, upsertedFiles: files)
            }
        }
        return indexed
    }

    func loadedRoot(containing fullPath: String) -> WorkspaceRootRecord? {
        rootStatesByID.values
            .map(\.root)
            .filter { fullPath == $0.standardizedFullPath || fullPath.hasPrefix($0.standardizedFullPath + "/") }
            .max { $0.standardizedFullPath.count < $1.standardizedFullPath.count }
    }

    func relativePath(for fullPath: String, rootPath: String) -> String {
        guard fullPath != rootPath else { return "" }
        let start = fullPath.index(fullPath.startIndex, offsetBy: rootPath.count)
        let suffix = fullPath[start...]
        return StandardizedPath.relative(String(suffix).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}
