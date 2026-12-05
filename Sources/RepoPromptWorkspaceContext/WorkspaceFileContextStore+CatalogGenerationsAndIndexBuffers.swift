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
    #if DEBUG
        func staticPathMatchSnapshotCacheCountForTesting() -> Int {
            staticPathMatchSnapshotsByScope.count
        }

        func searchCatalogSnapshotCacheCountForTesting() -> Int {
            searchCatalogSnapshotsByScope.count
        }

        func sessionCatalogGenerationForTesting(scope: WorkspaceLookupRootScope) -> UInt64? {
            sessionCatalogGenerationStatesByScope[scope]?.generation
        }
    #endif

    func scopedSnapshotGeneration(scope: WorkspaceLookupRootScope) -> UInt64 {
        scopedSnapshotGeneration(
            scope: scope,
            validationToken: searchCatalogSnapshotValidationToken(scope: scope)
        )
    }

    func scopedSnapshotGeneration(
        scope: WorkspaceLookupRootScope,
        validationToken: SearchCatalogSnapshotValidationToken
    ) -> UInt64 {
        switch validationToken {
        case let .staticScope(generation):
            return generation
        case .sessionBound:
            if let state = sessionCatalogGenerationStatesByScope[scope],
               state.validationToken == validationToken
            {
                return state.generation
            }
            nextSessionCatalogGeneration &+= 1
            let generation = nextSessionCatalogGeneration
            sessionCatalogGenerationStatesByScope[scope] = SessionCatalogGenerationState(
                validationToken: validationToken,
                generation: generation
            )
            return generation
        }
    }

    func searchCatalogSnapshotValidationToken(
        scope: WorkspaceLookupRootScope
    ) -> SearchCatalogSnapshotValidationToken {
        switch scope {
        case .visibleWorkspace, .visibleWorkspacePlusGitData, .allLoaded, .allLoadedExcludingGitData:
            var hasher = Hasher()
            hasher.combine((catalogGenerationsByScope[scope] ?? 0) &* 3 &+ scopeDiscriminator(scope))
            let followsPresentation = scope == .visibleWorkspace || scope == .visibleWorkspacePlusGitData
            for root in rootsForPathLookupIgnoringPublishedAuthority(scope: scope) {
                // Detach and reattach change membership without replacing a physical root.
                if followsPresentation { hasher.combine(root.id) }
                guard publishedSeededAuthorityFencesByRootID[root.id] != nil else { continue }
                if !followsPresentation { hasher.combine(root.id) }
                hasher.combine(publishedSeededAuthorityStatesByRootID[root.id]?.epoch ?? 0)
                hasher.combine(publishedSeededAuthorityIsQueryable(rootID: root.id))
            }
            let generation = UInt64(bitPattern: Int64(hasher.finalize()))
            return .staticScope(generation: generation)
        case let .sessionBoundWorkspace(logicalRootPaths, physicalRootPaths):
            let normalizedLogicalRootPaths = normalizedSessionSelectorPaths(logicalRootPaths).sorted()
            let normalizedPhysicalRootPaths = normalizedSessionSelectorPaths(physicalRootPaths).sorted()
            let dependencies = rootsForPathLookup(scope: scope).compactMap { root -> SearchCatalogRootDependency? in
                guard let state = rootStatesByID[root.id] else { return nil }
                return SearchCatalogRootDependency(
                    canonicalIdentity: root.standardizedFullPath,
                    rootID: root.id,
                    lifetimeID: state.lifetimeID,
                    generation: catalogGenerationsByRootID[root.id] ?? 0
                )
            }.sorted {
                if $0.canonicalIdentity == $1.canonicalIdentity {
                    return $0.rootID.uuidString < $1.rootID.uuidString
                }
                return $0.canonicalIdentity < $1.canonicalIdentity
            }
            return .sessionBound(
                logicalRootPaths: normalizedLogicalRootPaths,
                physicalRootPaths: normalizedPhysicalRootPaths,
                dependencies: dependencies
            )
        case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, _):
            let normalizedLogicalRootPaths = canonicalRoots.map(\.standardizedFullPath).sorted()
            let normalizedPhysicalRootPaths = physicalRoots.map(\.standardizedFullPath).sorted()
            let dependencies = rootsForPathLookup(scope: scope).compactMap { root -> SearchCatalogRootDependency? in
                guard let state = rootStatesByID[root.id] else { return nil }
                return SearchCatalogRootDependency(
                    canonicalIdentity: root.standardizedFullPath,
                    rootID: root.id,
                    lifetimeID: state.lifetimeID,
                    generation: catalogGenerationsByRootID[root.id] ?? 0
                )
            }.sorted {
                if $0.canonicalIdentity == $1.canonicalIdentity {
                    return $0.rootID.uuidString < $1.rootID.uuidString
                }
                return $0.canonicalIdentity < $1.canonicalIdentity
            }
            return .sessionBound(
                logicalRootPaths: normalizedLogicalRootPaths,
                physicalRootPaths: normalizedPhysicalRootPaths,
                dependencies: dependencies
            )
        }
    }

    func cacheSearchCatalogSnapshot(
        _ snapshot: WorkspaceSearchCatalogSnapshot,
        validationToken: SearchCatalogSnapshotValidationToken,
        capability: WorkspaceSearchCatalogAccessRequirement,
        scope: WorkspaceLookupRootScope,
        leasedShardIdentitiesByRootID: [UUID: ObjectIdentifier]
    ) {
        if searchCatalogSnapshotsByScope[scope] == nil,
           searchCatalogSnapshotsByScope.count >= Self.maxCachedSearchCatalogSnapshotScopes,
           let eviction = searchCatalogSnapshotsByScope.min(by: {
               $0.value.lastAccessSequence < $1.value.lastAccessSequence
           })
        {
            evictSearchCatalogSnapshots(
                scopes: [eviction.key],
                reasons: [.cacheCapacity],
                affectedRootIDs: Set(eviction.value.snapshot.roots.map(\.id)),
                affectedRootKinds: Set(eviction.value.snapshot.roots.map(\.kind))
            )
        }
        searchCatalogSnapshotsByScope[scope] = SearchCatalogSnapshotCacheEntry(
            validationToken: validationToken,
            capability: capability,
            snapshot: snapshot,
            leasedShardIdentitiesByRootID: leasedShardIdentitiesByRootID,
            lastAccessSequence: nextSearchCatalogAccessSequence()
        )
    }

    func nextSearchCatalogAccessSequence() -> UInt64 {
        nextSearchCatalogSnapshotAccessSequence &+= 1
        return nextSearchCatalogSnapshotAccessSequence
    }

    func scopeDiscriminator(_ scope: WorkspaceLookupRootScope) -> UInt64 {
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

    func withCodemapPathLocalCatalogMutation<T>(
        rootID: UUID,
        _ body: () throws -> T
    ) rethrows -> T {
        codemapPathLocalCatalogMutationDepthByRootID[rootID, default: 0] += 1
        defer {
            let next = (codemapPathLocalCatalogMutationDepthByRootID[rootID] ?? 1) - 1
            if next == 0 {
                codemapPathLocalCatalogMutationDepthByRootID.removeValue(forKey: rootID)
            } else {
                codemapPathLocalCatalogMutationDepthByRootID[rootID] = next
            }
        }
        return try body()
    }

    func bumpCatalogGenerations(
        affectedRootKinds: Set<WorkspaceRootKind>,
        affectedRootIDs: Set<UUID>
    ) {
        guard !affectedRootKinds.isEmpty || !affectedRootIDs.isEmpty else { return }
        for scope in WorkspaceFileContextStore.catalogGenerationScopes {
            guard scopeIncludesAnyRootKind(scope, affectedRootKinds) else { continue }
            catalogGenerationsByScope[scope] = (catalogGenerationsByScope[scope] ?? 0) &+ 1
            #if DEBUG
                Self.activePublicationInvalidationRecorder?.catalogGenerationAdvanceCount += 1
            #endif
        }
        let rootIDsToAdvance = affectedRootIDs.isEmpty
            ? Set(rootStatesByID.values.compactMap { affectedRootKinds.contains($0.root.kind) ? $0.root.id : nil })
            : affectedRootIDs
        for rootID in rootIDsToAdvance {
            let generation = (catalogGenerationsByRootID[rootID] ?? 0) &+ 1
            catalogGenerationsByRootID[rootID] = generation
            if let state = rootStatesByID[rootID] {
                fileExtensionSummariesByRootID[rootID] = FileExtensionCatalogSummary(
                    generation: generation,
                    extensions: Set(state.fileExtensionCounts.keys)
                )
            }
        }
        let rootIDsRequiringAuthorityFence = rootIDsToAdvance.filter {
            codemapPathLocalCatalogMutationDepthByRootID[$0] == nil
        }
        let rootEpochsRequiringAuthorityFence = Set(codemapSessionsByRootEpoch.keys)
            .union(codemapGraphIndexBuildLaunchesByRootEpoch.keys)
            .union(codemapEligibilityFlightsByRootEpoch.keys)
            .union(codemapCompletedEligibilityByRootEpoch.keys)
            .union(codemapGraphIndexBuildRetriesByRootEpoch.keys)
            .filter { rootIDsRequiringAuthorityFence.contains($0.rootID) }
        for rootEpoch in rootEpochsRequiringAuthorityFence {
            _ = detachCodemapSession(
                rootEpoch: rootEpoch,
                invalidationCommands: [.catalogAdvanced]
            )
        }
    }

    static let catalogGenerationScopes: [WorkspaceLookupRootScope] = [
        .visibleWorkspace,
        .visibleWorkspacePlusGitData,
        .allLoaded,
        .allLoadedExcludingGitData
    ]

    func scopeIncludesAnyRootKind(_ scope: WorkspaceLookupRootScope, _ kinds: Set<WorkspaceRootKind>) -> Bool {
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

    func normalizedSessionSelectorPaths(_ paths: Set<String>) -> Set<String> {
        Set(paths.map { StandardizedPath.absolute(($0 as NSString).expandingTildeInPath) })
    }

    func rootsForPathLookup(scope: WorkspaceLookupRootScope) -> [WorkspaceRootRecord] {
        rootsForPathLookupIgnoringPublishedAuthority(scope: scope).filter {
            publishedSeededAuthorityIsQueryable(rootID: $0.id)
        }
    }

    func rootsForPathLookupIgnoringPublishedAuthority(
        scope: WorkspaceLookupRootScope
    ) -> [WorkspaceRootRecord] {
        let allRoots = roots()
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

    func normalizeUserInputPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return (expanded as NSString).standardizingPath
    }

    @discardableResult
    func evictInvalidSearchCatalogSnapshots(
        reasons: Set<CatalogInvalidationReason>,
        affectedRootIDs: Set<UUID> = [],
        affectedRootKinds: Set<WorkspaceRootKind> = []
    ) -> [WorkspaceLookupRootScope] {
        let scopes = Set(searchCatalogSnapshotsByScope.compactMap { scope, entry in
            entry.validationToken == searchCatalogSnapshotValidationToken(scope: scope) ? nil : scope
        })
        return evictSearchCatalogSnapshots(
            scopes: scopes,
            reasons: reasons,
            affectedRootIDs: affectedRootIDs,
            affectedRootKinds: affectedRootKinds
        )
    }

    @discardableResult
    func evictSearchCatalogSnapshots(
        scopes: Set<WorkspaceLookupRootScope>,
        reasons: Set<CatalogInvalidationReason>,
        affectedRootIDs: Set<UUID> = [],
        affectedRootKinds: Set<WorkspaceRootKind> = []
    ) -> [WorkspaceLookupRootScope] {
        let evictedScopes = Array(scopes).filter { searchCatalogSnapshotsByScope.removeValue(forKey: $0) != nil }
        #if DEBUG
            Self.activePublicationInvalidationRecorder?.searchCatalogCacheClearCount += 1
            recordCatalogInvalidation(
                reasons: reasons,
                affectedRootIDs: affectedRootIDs,
                affectedRootKinds: affectedRootKinds,
                evictedScopes: evictedScopes
            )
        #endif
        return evictedScopes
    }

    func staleSearchContentSnapshot(for record: WorkspaceFileRecord) -> FileSearchContentSnapshot {
        FileSearchContentSnapshot(
            content: nil,
            contentRevision: nil,
            modificationDate: record.modificationDate ?? .distantPast,
            isFresh: false
        )
    }

    func searchContentRecordIsCurrent(
        _ record: WorkspaceFileRecord,
        invalidationEpoch: UInt64
    ) -> Bool {
        guard let current = file(rootID: record.rootID, relativePath: record.standardizedRelativePath),
              current.id == record.id
        else { return false }
        return (searchContentInvalidationEpochsByFileID[record.id] ?? 0) == invalidationEpoch
    }

    func pruneCatalogFileIfStillCurrent(_ record: WorkspaceFileRecord) async {
        guard let current = file(rootID: record.rootID, relativePath: record.standardizedRelativePath),
              current.id == record.id
        else { return }
        guard let state = rootStatesByID[current.rootID] else { return }
        _ = try? await fenceAndPruneCatalogFileMissingOnDisk(
            rootID: current.rootID,
            relativePath: current.standardizedRelativePath,
            publishDelta: true,
            expectedLifetimeID: state.lifetimeID,
            expectedFileID: current.id
        )
    }

    func retainSliceRebaseSource(
        content: String?,
        modificationDate: Date,
        file: WorkspaceFileRecord,
        rootLifetimeID: UUID
    ) {
        guard let content else { return }
        let byteCost = content.utf8.count
        guard byteCost <= Self.maxSliceRebaseSourceEntryBytes,
              let state = rootStatesByID[file.rootID],
              state.lifetimeID == rootLifetimeID,
              self.file(rootID: file.rootID, relativePath: file.standardizedRelativePath)?.id == file.id
        else { return }
        let key = SliceRebaseSourceCacheKey(
            rootID: file.rootID,
            rootLifetimeID: rootLifetimeID,
            fileID: file.id,
            relativePath: file.standardizedRelativePath
        )
        if let previous = sliceRebaseSourceEntries.removeValue(forKey: key) {
            sliceRebaseSourceEstimatedBytes -= previous.byteCost
        }
        sliceRebaseSourceAccessOrdinal &+= 1
        let snapshot = WorkspaceSliceRebaseSourceSnapshot(
            rootID: file.rootID,
            rootLifetimeID: rootLifetimeID,
            fileID: file.id,
            relativePath: file.standardizedRelativePath,
            fullPath: file.standardizedFullPath,
            text: content,
            modificationTime: modificationDate.timeIntervalSince1970
        )
        sliceRebaseSourceEntries[key] = SliceRebaseSourceCacheEntry(
            snapshot: snapshot,
            byteCost: byteCost,
            accessOrdinal: sliceRebaseSourceAccessOrdinal
        )
        sliceRebaseSourceEstimatedBytes += byteCost
        trimSliceRebaseSourcesIfNeeded()
    }

    func takeSliceRebaseSource(
        rootID: UUID,
        rootLifetimeID: UUID,
        file: WorkspaceFileRecord
    ) -> WorkspaceSliceRebaseSourceSnapshot? {
        let key = SliceRebaseSourceCacheKey(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            fileID: file.id,
            relativePath: file.standardizedRelativePath
        )
        guard let entry = sliceRebaseSourceEntries.removeValue(forKey: key) else { return nil }
        sliceRebaseSourceEstimatedBytes -= entry.byteCost
        guard entry.snapshot.fullPath == file.standardizedFullPath else { return nil }
        if let recordTime = file.modificationDate?.timeIntervalSince1970,
           abs(recordTime - entry.snapshot.modificationTime) > 0.001
        {
            return nil
        }
        return entry.snapshot
    }

    func trimSliceRebaseSourcesIfNeeded() {
        while sliceRebaseSourceEntries.count > Self.maxSliceRebaseSourceEntryCount
            || sliceRebaseSourceEstimatedBytes > Self.maxSliceRebaseSourceTotalBytes
        {
            guard let oldest = sliceRebaseSourceEntries.min(by: { $0.value.accessOrdinal < $1.value.accessOrdinal }) else {
                break
            }
            sliceRebaseSourceEstimatedBytes -= oldest.value.byteCost
            sliceRebaseSourceEntries.removeValue(forKey: oldest.key)
        }
    }

    func clearSliceRebaseSources() {
        sliceRebaseSourceEntries.removeAll(keepingCapacity: true)
        sliceRebaseSourceEstimatedBytes = 0
    }

    func removeSliceRebaseSources(
        rootID: UUID,
        rootLifetimeID: UUID? = nil,
        fileID: UUID? = nil
    ) {
        let keys = sliceRebaseSourceEntries.keys.filter { key in
            guard key.rootID == rootID else { return false }
            if let rootLifetimeID, key.rootLifetimeID != rootLifetimeID { return false }
            if let fileID, key.fileID != fileID { return false }
            return true
        }
        for key in keys {
            if let removed = sliceRebaseSourceEntries.removeValue(forKey: key) {
                sliceRebaseSourceEstimatedBytes -= removed.byteCost
            }
        }
    }

    package func sliceRebasePathState(fullPath rawFullPath: String) -> WorkspaceSliceRebasePathState? {
        let fullPath = StandardizedPath.absolute(rawFullPath)
        guard let root = rootStatesByID.values
            .map(\.root)
            .filter({ fullPath == $0.standardizedFullPath || fullPath.hasPrefix($0.standardizedFullPath + "/") })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count }),
            let state = rootStatesByID[root.id]
        else { return nil }
        return WorkspaceSliceRebasePathState(
            rootID: root.id,
            rootLifetimeID: state.lifetimeID,
            rootKind: root.kind,
            appliedIndexGeneration: appliedIndexGenerationsByRootID[root.id] ?? 0
        )
    }

    package func sliceRebaseFileIsCurrent(
        rootID: UUID,
        rootLifetimeID: UUID,
        fileID: UUID,
        relativePath: String,
        fullPath: String
    ) -> Bool {
        guard let state = rootStatesByID[rootID], state.lifetimeID == rootLifetimeID,
              let current = file(rootID: rootID, relativePath: relativePath)
        else { return false }
        return current.id == fileID && current.standardizedFullPath == StandardizedPath.absolute(fullPath)
    }

    func invalidateSearchContent(_ file: WorkspaceFileRecord) {
        let key = WorkspaceSearchContentCacheKey(
            rootID: file.rootID,
            fileID: file.id,
            standardizedRelativePath: file.standardizedRelativePath
        )
        #if DEBUG
            if let recorder = Self.activePublicationInvalidationRecorder {
                recorder.contentInvalidationCount += 1
                recorder.distinctContentKeys.insert(key)
            }
        #endif
        nextSearchContentInvalidationEpoch &+= 1
        let invalidationEpoch = nextSearchContentInvalidationEpoch
        searchContentInvalidationEpochsByFileID[file.id] = invalidationEpoch
        if let activePublicationInvalidationBatch {
            activePublicationInvalidationBatch.searchContentInvalidations.record(key, through: invalidationEpoch)
            return
        }
        let tokenIdentity = TokenAccountingFileIdentity(
            rootID: file.rootID,
            fileID: file.id,
            standardizedRelativePath: file.standardizedRelativePath
        )
        Task(priority: .utility) {
            await searchDecodedContentCache.invalidate(key, through: invalidationEpoch)
            await interactiveReadCache.invalidate(key, through: invalidationEpoch)
            await tokenAccountingActor.invalidate(tokenIdentity, through: invalidationEpoch)
        }
    }

    func invalidateRetainedSearchContentForRecoveryUncertainty(rootID: UUID) async {
        guard let state = rootStatesByID[rootID] else { return }
        var invalidations = WorkspaceSearchContentInvalidationBatch()
        for fileID in state.fileIDsByRelativePath.values {
            guard let file = filesByID[fileID] else { continue }
            let key = WorkspaceSearchContentCacheKey(
                rootID: file.rootID,
                fileID: file.id,
                standardizedRelativePath: file.standardizedRelativePath
            )
            nextSearchContentInvalidationEpoch &+= 1
            let invalidationEpoch = nextSearchContentInvalidationEpoch
            searchContentInvalidationEpochsByFileID[file.id] = invalidationEpoch
            invalidations.record(key, through: invalidationEpoch)
        }
        guard !invalidations.isEmpty else { return }
        await searchDecodedContentCache.invalidate(invalidations)
        await interactiveReadCache.invalidate(invalidations)
        await tokenAccountingActor.invalidate(invalidations)
    }

    func finalizePublicationInvalidations(_ batch: PublicationInvalidationBatch) {
        if batch.topologyInvalidationRequested {
            performPathMatchSnapshotInvalidation(
                affectedRootKinds: batch.affectedRootKinds,
                reasons: batch.reasons.isEmpty ? [.fileSystemPublication] : batch.reasons,
                affectedRootIDs: batch.affectedRootIDs
            )
        }
        guard !batch.searchContentInvalidations.isEmpty else { return }
        #if DEBUG
            Self.activePublicationInvalidationRecorder?.decodedCacheInvalidationRequestCount += 1
        #endif
        let searchContentInvalidations = batch.searchContentInvalidations
        Task(priority: .utility) {
            await searchDecodedContentCache.invalidate(searchContentInvalidations)
            await interactiveReadCache.invalidate(searchContentInvalidations)
            await tokenAccountingActor.invalidate(searchContentInvalidations)
        }
    }

    func invalidatePathMatchSnapshot(
        affectedRootKinds: Set<WorkspaceRootKind>,
        reason: CatalogInvalidationReason = .catalogMutation,
        affectedRootIDs: Set<UUID> = []
    ) {
        if let activePublicationInvalidationBatch {
            activePublicationInvalidationBatch.topologyInvalidationRequested = true
            activePublicationInvalidationBatch.affectedRootKinds.formUnion(affectedRootKinds)
            activePublicationInvalidationBatch.affectedRootIDs.formUnion(affectedRootIDs)
            activePublicationInvalidationBatch.reasons.insert(.fileSystemPublication)
            return
        }
        performPathMatchSnapshotInvalidation(
            affectedRootKinds: affectedRootKinds,
            reasons: [reason],
            affectedRootIDs: affectedRootIDs
        )
    }

    func performPathMatchSnapshotInvalidation(
        affectedRootKinds: Set<WorkspaceRootKind>,
        reasons: Set<CatalogInvalidationReason>,
        affectedRootIDs: Set<UUID>
    ) {
        #if DEBUG
            Self.activePublicationInvalidationRecorder?.topologyInvalidationCount += 1
        #endif
        bumpCatalogGenerations(
            affectedRootKinds: affectedRootKinds,
            affectedRootIDs: affectedRootIDs
        )
        // Keep the previous immutable shard until the canonical applied-index batch arrives.
        // The batch either publishes a contiguous patch or replaces it from the authoritative root snapshot.
        evictInvalidSearchCatalogSnapshots(
            reasons: reasons,
            affectedRootIDs: affectedRootIDs,
            affectedRootKinds: affectedRootKinds
        )
        let stalePathMatchIdentities = Set(pathMatchSnapshotIdentitiesByScope.compactMap { scope, identity in
            identity == pathMatchCacheIdentity(scope: scope) ? nil : identity
        })
        pathMatchSnapshotIdentitiesByScope = pathMatchSnapshotIdentitiesByScope.filter { scope, identity in
            identity == pathMatchCacheIdentity(scope: scope)
        }
        staticPathMatchSnapshotsByScope = staticPathMatchSnapshotsByScope.filter { scope, entry in
            entry.snapshot.cacheIdentity == pathMatchCacheIdentity(scope: scope)
        }
        invalidatePathMatchCache(snapshotIdentities: stalePathMatchIdentities)
    }

    func invalidatePathMatchCache(snapshotIdentities: Set<PathMatchCacheIdentity>) {
        guard !snapshotIdentities.isEmpty else { return }
        #if DEBUG
            Self.activePublicationInvalidationRecorder?.pathWorkerInvalidationRequestCount += 1
        #endif
        Task { await pathMatchWorker.invalidateCache(snapshotIdentities: snapshotIdentities) }
    }

    func indexFolder(relativePath: String, root: WorkspaceRootRecord) {
        guard var state = rootStatesByID[root.id] else { return }
        var stagedIndexes = RootIndexBuffers()
        indexFolders([FSItemDTO(relativePath: relativePath, isDirectory: true, hierarchy: relativePath.split(separator: "/").count)], root: root, state: &state, indexes: &stagedIndexes)
        commit(stagedIndexes)
        rootStatesByID[root.id] = state
        if let folder = folder(rootID: root.id, relativePath: relativePath) {
            promoteFolderToDiscoverable(folder)
        }
        invalidatePathMatchSnapshot(affectedRootKinds: [root.kind], affectedRootIDs: [root.id])
    }

    func indexFile(relativePath: String, root: WorkspaceRootRecord, managedOnly: Bool = false) {
        guard rootStatesByID[root.id] != nil else { return }
        let existingFolderPaths = managedOnly
            ? Set(rootStatesByID[root.id]!.folderIDsByRelativePath.keys)
            : Set<String>()
        var stagedIndexes = RootIndexBuffers()
        indexFiles([FSItemDTO(relativePath: relativePath, isDirectory: false, hierarchy: relativePath.split(separator: "/").count)], root: root, state: &rootStatesByID[root.id]!, indexes: &stagedIndexes)
        commit(stagedIndexes)
        if let file = file(rootID: root.id, relativePath: relativePath) {
            if managedOnly {
                if managedOnlyFileIDs.insert(file.id).inserted {
                    removeFileExtension(file, state: &rootStatesByID[root.id]!)
                }
                for folder in newlyIndexedParentFolders(for: relativePath, rootID: root.id, existingFolderPaths: existingFolderPaths) {
                    managedOnlyFolderIDs.insert(folder.id)
                }
            } else {
                promoteToDiscoverable(file)
            }
        }
        invalidatePathMatchSnapshot(affectedRootKinds: [root.kind], affectedRootIDs: [root.id])
    }

    func discoverableParentFolders(for fileRelativePath: String, rootID: UUID) -> [WorkspaceFolderRecord] {
        guard let state = rootStatesByID[rootID] else { return [] }
        let standardizedPath = StandardizedPath.relative(fileRelativePath)
        var current = (standardizedPath as NSString).deletingLastPathComponent
        var folders: [WorkspaceFolderRecord] = []
        while !current.isEmpty, current != "." {
            let key = StandardizedPath.relative(current)
            if let folderID = state.folderIDsByRelativePath[key],
               isDiscoverableFolderID(folderID),
               let folder = foldersByID[folderID]
            {
                folders.append(folder)
            }
            let next = (key as NSString).deletingLastPathComponent
            guard next != key else { break }
            current = next
        }
        return folders.sorted { $0.standardizedRelativePath < $1.standardizedRelativePath }
    }

    func newlyIndexedParentFolders(
        for fileRelativePath: String,
        rootID: UUID,
        existingFolderPaths: Set<String>
    ) -> [WorkspaceFolderRecord] {
        guard let state = rootStatesByID[rootID] else { return [] }
        let standardizedPath = StandardizedPath.relative(fileRelativePath)
        let parentPath = (standardizedPath as NSString).deletingLastPathComponent
        guard !parentPath.isEmpty, parentPath != "." else { return [] }
        var folders: [WorkspaceFolderRecord] = []
        var current = parentPath
        while !current.isEmpty, current != "." {
            let key = StandardizedPath.relative(current)
            if !existingFolderPaths.contains(key),
               let folderID = state.folderIDsByRelativePath[key],
               let folder = foldersByID[folderID]
            {
                folders.append(folder)
            }
            let next = (key as NSString).deletingLastPathComponent
            guard next != key else { break }
            current = next
        }
        return folders.sorted { $0.standardizedRelativePath < $1.standardizedRelativePath }
    }

    func publishAppliedIndexEvent(
        root: WorkspaceRootRecord,
        upsertedFiles: [WorkspaceFileRecord] = [],
        upsertedFolders: [WorkspaceFolderRecord] = [],
        removedFileIDs: [UUID] = [],
        removedFolderIDs: [UUID] = [],
        removedFilePaths: [String] = [],
        removedFolderPaths: [String] = [],
        modifiedFileIDs: [UUID] = [],
        modifiedFolderIDs: [UUID] = [],
        requiresFullResync: Bool = false
    ) {
        let upsertedFiles = upsertedFiles.filter { isDiscoverableFileID($0.id) }
        let upsertedFolders = upsertedFolders.filter { isDiscoverableFolderID($0.id) }
        let modifiedFileIDs = modifiedFileIDs.filter(isDiscoverableFileID)
        let modifiedFolderIDs = modifiedFolderIDs.filter(isDiscoverableFolderID)
        guard requiresFullResync || !upsertedFiles.isEmpty || !upsertedFolders.isEmpty || !removedFileIDs.isEmpty || !removedFolderIDs.isEmpty || !removedFilePaths.isEmpty || !removedFolderPaths.isEmpty || !modifiedFileIDs.isEmpty || !modifiedFolderIDs.isEmpty else { return }
        let rootLifetimeID = rootStatesByID[root.id]?.lifetimeID
        let modifiedFileSourceSnapshotsByID: [UUID: WorkspaceSliceRebaseSourceSnapshot] = Dictionary(
            uniqueKeysWithValues: modifiedFileIDs.compactMap { fileID -> (UUID, WorkspaceSliceRebaseSourceSnapshot)? in
                guard let rootLifetimeID,
                      let file = filesByID[fileID],
                      let snapshot = takeSliceRebaseSource(
                          rootID: root.id,
                          rootLifetimeID: rootLifetimeID,
                          file: file
                      )
                else { return nil }
                return (fileID, snapshot)
            }
        )
        let generation = nextAppliedIndexGeneration(forRootID: root.id)
        #if DEBUG
            WorkspaceApplyEditsRebaseProbeHooks.recordAppliedIndexModification(
                rootID: root.id,
                fileIDs: modifiedFileIDs,
                generation: generation
            )
        #endif
        yieldAppliedIndexEvent(WorkspaceAppliedIndexBatchEvent(
            rootID: root.id,
            rootPath: root.standardizedFullPath,
            generation: generation,
            rootLifetimeID: rootLifetimeID,
            modifiedFileSourceSnapshotsByID: modifiedFileSourceSnapshotsByID,
            upsertedFiles: upsertedFiles.sorted {
                #if DEBUG
                    indexDeltaPublicationWorkForTesting?.eventSortComparisons += 1
                #endif
                return $0.standardizedRelativePath < $1.standardizedRelativePath
            },
            upsertedFolders: upsertedFolders.sorted {
                #if DEBUG
                    indexDeltaPublicationWorkForTesting?.eventSortComparisons += 1
                #endif
                return $0.standardizedRelativePath < $1.standardizedRelativePath
            },
            removedFileIDs: removedFileIDs,
            removedFolderIDs: removedFolderIDs,
            removedFilePaths: removedFilePaths.sorted(),
            removedFolderPaths: removedFolderPaths.sorted(),
            modifiedFileIDs: modifiedFileIDs,
            modifiedFolderIDs: modifiedFolderIDs,
            requiresFullResync: requiresFullResync
        ))
    }

    func removeFile(relativePath: String, rootID: UUID) {
        guard var state = rootStatesByID[rootID] else { return }
        let removedFileID = removeFile(relativePath: relativePath, state: &state)
        rootStatesByID[rootID] = state
        if removedFileID != nil {
            invalidatePathMatchSnapshot(affectedRootKinds: [state.root.kind], affectedRootIDs: [state.root.id])
        }
    }

    @discardableResult
    func removeFile(relativePath: String, state: inout RootState) -> UUID? {
        let key = StandardizedPath.relative(relativePath)
        guard let fileID = state.fileIDsByRelativePath.removeValue(forKey: key),
              let file = filesByID.removeValue(forKey: fileID)
        else { return nil }
        removeSliceRebaseSources(rootID: file.rootID, fileID: fileID)
        invalidateSearchContent(file)
        searchContentInvalidationEpochsByFileID.removeValue(forKey: fileID)
        fileIDsByStandardizedFullPath.removeValue(forKey: file.standardizedFullPath)
        if managedOnlyFileIDs.remove(fileID) == nil {
            removeFileExtension(file, state: &state)
        }
        if let parentID = file.parentFolderID {
            state.childFileIDsByFolderID[parentID]?.removeAll { $0 == fileID }
        }
        return fileID
    }

    func removeFolderTree(relativePath: String, rootID: UUID) -> (fileIDs: [UUID], folderIDs: [UUID], filePaths: [String], folderPaths: [String]) {
        guard var state = rootStatesByID[rootID] else { return ([], [], [], []) }
        let key = StandardizedPath.relative(relativePath)
        guard !key.isEmpty,
              let folderID = state.folderIDsByRelativePath[key],
              let folder = foldersByID[folderID]
        else { return ([], [], [], []) }

        let filePaths = state.fileIDsByRelativePath.keys
            .filter { $0 == key || $0.hasPrefix(key + "/") }
        var removedFileIDs: [UUID] = []
        var removedFilePaths: [String] = []
        for path in filePaths {
            let wasDiscoverable = state.fileIDsByRelativePath[path].map(isDiscoverableFileID) ?? false
            if let removedFileID = removeFile(relativePath: path, state: &state), wasDiscoverable {
                removedFileIDs.append(removedFileID)
                removedFilePaths.append(path)
            }
        }

        let folderPaths = state.folderIDsByRelativePath.keys
            .filter { $0 == key || $0.hasPrefix(key + "/") }
            .sorted { $0.count > $1.count }
        var removedFolderIDs: [UUID] = []
        var removedFolderPaths: [String] = []
        for path in folderPaths {
            guard let id = state.folderIDsByRelativePath.removeValue(forKey: path),
                  let removed = foldersByID.removeValue(forKey: id)
            else { continue }
            let wasDiscoverable = isDiscoverableFolderID(id)
            if wasDiscoverable {
                removedFolderIDs.append(id)
                removedFolderPaths.append(path)
            }
            managedOnlyFolderIDs.remove(id)
            folderIDsByStandardizedFullPath.removeValue(forKey: removed.standardizedFullPath)
            if let parentID = removed.parentFolderID {
                state.childFolderIDsByFolderID[parentID]?.removeAll { $0 == id }
            }
            state.childFolderIDsByFolderID.removeValue(forKey: id)
            state.childFileIDsByFolderID.removeValue(forKey: id)
        }

        if let parentID = folder.parentFolderID {
            state.childFolderIDsByFolderID[parentID]?.removeAll { $0 == folderID }
        }
        rootStatesByID[rootID] = state
        invalidatePathMatchSnapshot(affectedRootKinds: [state.root.kind], affectedRootIDs: [state.root.id])
        return (removedFileIDs, removedFolderIDs, removedFilePaths, removedFolderPaths)
    }

    func isDiscoverableFileID(_ fileID: UUID) -> Bool {
        !managedOnlyFileIDs.contains(fileID)
    }

    func isDiscoverableFolderID(_ folderID: UUID) -> Bool {
        !managedOnlyFolderIDs.contains(folderID)
    }

    func promoteToDiscoverable(_ file: WorkspaceFileRecord) {
        if managedOnlyFileIDs.remove(file.id) != nil {
            let ext = (file.name as NSString).pathExtension.lowercased()
            rootStatesByID[file.rootID]?.fileExtensionCounts[ext, default: 0] += 1
        }
        if let folderID = file.parentFolderID, let folder = foldersByID[folderID] {
            promoteFolderToDiscoverable(folder)
        }
    }

    func removeFileExtension(_ file: WorkspaceFileRecord, state: inout RootState) {
        let ext = (file.name as NSString).pathExtension.lowercased()
        let remaining = (state.fileExtensionCounts[ext] ?? 0) - 1
        if remaining > 0 {
            state.fileExtensionCounts[ext] = remaining
        } else {
            state.fileExtensionCounts.removeValue(forKey: ext)
        }
    }

    func promoteFolderToDiscoverable(_ folder: WorkspaceFolderRecord) {
        var folderID: UUID? = folder.id
        while let id = folderID {
            managedOnlyFolderIDs.remove(id)
            folderID = foldersByID[id]?.parentFolderID
        }
    }

    func yieldCodemapMarkerReadiness(_ event: WorkspaceCodemapMarkerReadinessEvent) {
        for continuation in codemapMarkerReadinessContinuations.values {
            continuation.yield(event)
        }
    }

    func isRootLifetimeCurrent(rootID: UUID, expectedLifetimeID: UUID?) -> Bool {
        guard let state = rootStatesByID[rootID] else { return false }
        guard let expectedLifetimeID else { return true }
        return state.lifetimeID == expectedLifetimeID
    }

    func state(for rootID: UUID) throws -> RootState {
        guard let state = rootStatesByID[rootID] else {
            throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
        }
        return state
    }

    func managedOnlyAncestorFolderIDs(for fileIDs: Set<UUID>) -> Set<UUID> {
        var folderIDs = Set<UUID>()
        for fileID in fileIDs {
            var folderID = filesByID[fileID]?.parentFolderID
            while let currentFolderID = folderID {
                folderIDs.insert(currentFolderID)
                folderID = foldersByID[currentFolderID]?.parentFolderID
            }
        }
        return folderIDs
    }

    func makeFileTreeFolderSnapshot(
        _ folder: WorkspaceFolderRecord,
        rootStandardizedPath: String,
        state: RootState,
        visited: inout Set<UUID>,
        renderableCodemapFileIDs: Set<UUID>,
        explicitlyIncludedManagedOnlyFileIDs: Set<UUID> = [],
        explicitlyIncludedManagedOnlyFolderIDs: Set<UUID> = []
    ) -> FileTreeFolderSnapshot? {
        guard visited.insert(folder.id).inserted else { return nil }

        let childFolders = (state.childFolderIDsByFolderID[folder.id] ?? [])
            .filter { isDiscoverableFolderID($0) || explicitlyIncludedManagedOnlyFolderIDs.contains($0) }
            .compactMap { foldersByID[$0] }
            .sorted { $0.name < $1.name }
        let childFiles = (state.childFileIDsByFolderID[folder.id] ?? [])
            .filter { isDiscoverableFileID($0) || explicitlyIncludedManagedOnlyFileIDs.contains($0) }
            .compactMap { filesByID[$0] }
            .sorted { $0.name < $1.name }

        var children: [FileTreeNodeSnapshot] = []
        children.reserveCapacity(childFolders.count + childFiles.count)
        for childFolder in childFolders {
            if let snapshot = makeFileTreeFolderSnapshot(
                childFolder,
                rootStandardizedPath: rootStandardizedPath,
                state: state,
                visited: &visited,
                renderableCodemapFileIDs: renderableCodemapFileIDs,
                explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs
            ) {
                children.append(.folder(snapshot))
            }
        }
        for file in childFiles {
            children.append(.file(FileTreeFileSnapshot(
                id: file.id,
                name: file.name,
                fileExtension: (file.name as NSString).pathExtension.isEmpty ? nil : (file.name as NSString).pathExtension,
                hasCodeMap: renderableCodemapFileIDs.contains(file.id)
            )))
        }

        return FileTreeFolderSnapshot(
            id: folder.id,
            name: folder.name,
            fullPath: folder.fullPath,
            standardizedFullPath: folder.standardizedFullPath,
            standardizedRootPath: rootStandardizedPath,
            children: children
        )
    }

    func commit(_ indexes: RootIndexBuffers) {
        foldersByID.merge(indexes.foldersByID) { _, new in new }
        filesByID.merge(indexes.filesByID) { _, new in new }
        folderIDsByStandardizedFullPath.merge(indexes.folderIDsByStandardizedFullPath) { _, new in new }
        fileIDsByStandardizedFullPath.merge(indexes.fileIDsByStandardizedFullPath) { _, new in new }
    }

    func indexFolders(_ items: [FSItemDTO], root: WorkspaceRootRecord, state: inout RootState, indexes: inout RootIndexBuffers) {
        for item in items {
            let relativePath = StandardizedPath.relative(item.relativePath)
            guard state.folderIDsByRelativePath[relativePath] == nil else { continue }
            let parentPath = (relativePath as NSString).deletingLastPathComponent
            let parentID = ensureParentFolderID(for: parentPath, root: root, state: &state, indexes: &indexes)
            let folder = WorkspaceFolderRecord(
                rootID: root.id,
                name: URL(fileURLWithPath: relativePath).lastPathComponent,
                relativePath: relativePath,
                fullPath: (root.fullPath as NSString).appendingPathComponent(relativePath),
                parentFolderID: parentID
            )
            indexes.foldersByID[folder.id] = folder
            indexes.folderIDsByStandardizedFullPath[folder.standardizedFullPath] = folder.id
            state.folderIDsByRelativePath[folder.standardizedRelativePath] = folder.id
            state.childFolderIDsByFolderID[parentID, default: []].append(folder.id)
        }
    }

    func indexFiles(_ items: [FSItemDTO], root: WorkspaceRootRecord, state: inout RootState, indexes: inout RootIndexBuffers) {
        for item in items {
            #if DEBUG
                if indexDeltaPublicationWorkForTesting != nil,
                   !isKnownUniquelyReferenced(&state.mutationOwnership)
                {
                    // Charge the inventory exposed to copy-on-write at this
                    // mutation, then detach the probe along with this value.
                    // One initial snapshot is bounded; a copied root per file is not.
                    indexDeltaPublicationWorkForTesting?.sharedRootInventoryRecords +=
                        state.fileIDsByRelativePath.count + state.folderIDsByRelativePath.count
                    state.mutationOwnership = RootMutationOwnership()
                }
                indexDeltaPublicationWorkForTesting?.indexedFileVisits += 1
            #endif
            let relativePath = StandardizedPath.relative(item.relativePath)
            guard state.fileIDsByRelativePath[relativePath] == nil else { continue }
            let parentID = ensureParentFolderID(for: (relativePath as NSString).deletingLastPathComponent, root: root, state: &state, indexes: &indexes)
            let file = WorkspaceFileRecord(
                rootID: root.id,
                name: URL(fileURLWithPath: relativePath).lastPathComponent,
                relativePath: relativePath,
                fullPath: (root.fullPath as NSString).appendingPathComponent(relativePath),
                parentFolderID: parentID
            )
            let ext = (file.name as NSString).pathExtension.lowercased()
            state.fileExtensionCounts[ext, default: 0] += 1
            indexes.filesByID[file.id] = file
            indexes.fileIDsByStandardizedFullPath[file.standardizedFullPath] = file.id
            state.fileIDsByRelativePath[file.standardizedRelativePath] = file.id
            state.childFileIDsByFolderID[parentID, default: []].append(file.id)
        }
    }

    func ensureParentFolderID(for relativePath: String, root: WorkspaceRootRecord, state: inout RootState, indexes: inout RootIndexBuffers) -> UUID {
        #if DEBUG
            indexDeltaPublicationWorkForTesting?.parentFolderProbes += 1
        #endif
        let key = StandardizedPath.relative(relativePath)
        if key.isEmpty || key == "." { return root.id }
        if let existing = state.folderIDsByRelativePath[key] { return existing }

        let parentPath = (key as NSString).deletingLastPathComponent
        let parentID = ensureParentFolderID(for: parentPath, root: root, state: &state, indexes: &indexes)
        let folder = WorkspaceFolderRecord(
            rootID: root.id,
            name: URL(fileURLWithPath: key).lastPathComponent,
            relativePath: key,
            fullPath: (root.fullPath as NSString).appendingPathComponent(key),
            parentFolderID: parentID
        )
        indexes.foldersByID[folder.id] = folder
        indexes.folderIDsByStandardizedFullPath[folder.standardizedFullPath] = folder.id
        state.folderIDsByRelativePath[folder.standardizedRelativePath] = folder.id
        state.childFolderIDsByFolderID[parentID, default: []].append(folder.id)
        return folder.id
    }
}
