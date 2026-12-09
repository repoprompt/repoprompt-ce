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
        struct CatalogSortProjection {
            let file: WorkspaceFileRecord
            let standardizedSortPath: String
        }

        func debugAuthoritativeCatalogSortProbe(
            rootScope: WorkspaceLookupRootScope,
            warmupCount: Int = 1,
            measuredCount: Int = 3
        ) -> WorkspaceCatalogSortAttributionProbe {
            guard rootScopeAvailability(rootScope) == .available else {
                return WorkspaceCatalogSortAttributionProbe(
                    status: .unavailable,
                    sourceFileCount: 0,
                    sourceFolderCount: 0,
                    samples: [],
                    directAndProjectedOrdersMatch: true,
                    firstMismatchIndex: nil,
                    orderedFileIDs: []
                )
            }

            let roots = rootsForPathLookup(scope: rootScope)
            let usesRootLocalFileOrder = roots.count == 1
            let allowedRootIDs = Set(roots.map(\.id))
            let sourceFiles = filesByID.values.filter {
                allowedRootIDs.contains($0.rootID) && isDiscoverableFileID($0.id)
            }
            let sourceFolders = foldersByID.values.filter {
                allowedRootIDs.contains($0.rootID) && isDiscoverableFolderID($0.id)
            }
            guard !sourceFiles.isEmpty || !sourceFolders.isEmpty else {
                return WorkspaceCatalogSortAttributionProbe(
                    status: .empty,
                    sourceFileCount: 0,
                    sourceFolderCount: 0,
                    samples: [],
                    directAndProjectedOrdersMatch: true,
                    firstMismatchIndex: nil,
                    orderedFileIDs: []
                )
            }

            func directFilePrecedes(_ lhs: WorkspaceFileRecord, _ rhs: WorkspaceFileRecord) -> Bool {
                usesRootLocalFileOrder
                    ? Self.searchRootCatalogFilePrecedes(lhs, rhs)
                    : Self.searchCatalogFilePrecedes(lhs, rhs)
            }

            func projectionPrecedes(_ lhs: CatalogSortProjection, _ rhs: CatalogSortProjection) -> Bool {
                switch Self.compareUTF8Binary(lhs.standardizedSortPath, rhs.standardizedSortPath) {
                case .orderedAscending:
                    true
                case .orderedDescending:
                    false
                case .orderedSame:
                    Self.compareUTF8Binary(
                        lhs.file.id.uuidString,
                        rhs.file.id.uuidString
                    ) == .orderedAscending
                }
            }

            func timedDirectFileSort() -> (nanoseconds: UInt64, files: [WorkspaceFileRecord]) {
                let start = WorkspaceFileSearchDebugTiming.now()
                let files = sourceFiles.sorted(by: directFilePrecedes)
                let end = WorkspaceFileSearchDebugTiming.now()
                return (
                    WorkspaceFileSearchDebugTiming.elapsed(since: start, through: end),
                    files
                )
            }

            func timedProjectedPipeline() -> (
                keyNanoseconds: UInt64,
                assemblyNanoseconds: UInt64,
                sortNanoseconds: UInt64,
                mappingNanoseconds: UInt64,
                projections: [CatalogSortProjection],
                files: [WorkspaceFileRecord]
            ) {
                let keyStart = WorkspaceFileSearchDebugTiming.now()
                let standardizedSortPaths = sourceFiles.map {
                    usesRootLocalFileOrder
                        ? $0.standardizedRelativePath
                        : $0.standardizedFullPath
                }
                let keyEnd = WorkspaceFileSearchDebugTiming.now()

                let assemblyStart = WorkspaceFileSearchDebugTiming.now()
                let projections = zip(sourceFiles, standardizedSortPaths).map {
                    CatalogSortProjection(file: $0.0, standardizedSortPath: $0.1)
                }
                let assemblyEnd = WorkspaceFileSearchDebugTiming.now()

                let sortStart = WorkspaceFileSearchDebugTiming.now()
                let orderedProjections = projections.sorted(by: projectionPrecedes)
                let sortEnd = WorkspaceFileSearchDebugTiming.now()

                let mappingStart = WorkspaceFileSearchDebugTiming.now()
                let orderedFiles = orderedProjections.map(\.file)
                let mappingEnd = WorkspaceFileSearchDebugTiming.now()

                return (
                    WorkspaceFileSearchDebugTiming.elapsed(since: keyStart, through: keyEnd),
                    WorkspaceFileSearchDebugTiming.elapsed(since: assemblyStart, through: assemblyEnd),
                    WorkspaceFileSearchDebugTiming.elapsed(since: sortStart, through: sortEnd),
                    WorkspaceFileSearchDebugTiming.elapsed(since: mappingStart, through: mappingEnd),
                    projections,
                    orderedFiles
                )
            }

            let excludedWarmupCount = max(0, warmupCount)
            let retainedMeasuredCount = max(0, measuredCount)
            var samples: [WorkspaceCatalogSortAttributionSample] = []
            samples.reserveCapacity(retainedMeasuredCount)
            var allOrdersMatch = true
            var firstMismatchIndex: Int?
            var orderedFileIDs: [UUID] = []

            for repetitionIndex in 0 ..< (excludedWarmupCount + retainedMeasuredCount) {
                let direct: (nanoseconds: UInt64, files: [WorkspaceFileRecord])
                let projected: (
                    keyNanoseconds: UInt64,
                    assemblyNanoseconds: UInt64,
                    sortNanoseconds: UInt64,
                    mappingNanoseconds: UInt64,
                    projections: [CatalogSortProjection],
                    files: [WorkspaceFileRecord]
                )
                if repetitionIndex.isMultiple(of: 2) {
                    direct = timedDirectFileSort()
                    projected = timedProjectedPipeline()
                } else {
                    projected = timedProjectedPipeline()
                    direct = timedDirectFileSort()
                }

                let folderStart = WorkspaceFileSearchDebugTiming.now()
                _ = sourceFolders.sorted(by: Self.searchCatalogFolderPrecedes)
                let folderEnd = WorkspaceFileSearchDebugTiming.now()
                let directIDs = direct.files.map(\.id)
                let projectedIDs = projected.files.map(\.id)
                let sharedIndexRange = 0 ..< min(directIDs.count, projectedIDs.count)
                let mismatchIndex = sharedIndexRange.first { directIDs[$0] != projectedIDs[$0] }
                    ?? (directIDs.count == projectedIDs.count ? nil : sharedIndexRange.upperBound)
                let ordersMatch = mismatchIndex == nil

                var directFileComparatorCalls = 0
                _ = sourceFiles.sorted {
                    directFileComparatorCalls += 1
                    return directFilePrecedes($0, $1)
                }
                var projectedFileComparatorCalls = 0
                _ = projected.projections.sorted {
                    projectedFileComparatorCalls += 1
                    return projectionPrecedes($0, $1)
                }
                var folderComparatorCalls = 0
                _ = sourceFolders.sorted {
                    folderComparatorCalls += 1
                    return Self.searchCatalogFolderPrecedes($0, $1)
                }

                guard repetitionIndex >= excludedWarmupCount else { continue }
                if orderedFileIDs.isEmpty {
                    orderedFileIDs = directIDs
                }
                allOrdersMatch = allOrdersMatch && ordersMatch
                if firstMismatchIndex == nil {
                    firstMismatchIndex = mismatchIndex
                }
                samples.append(WorkspaceCatalogSortAttributionSample(
                    directFileSortNanoseconds: direct.nanoseconds,
                    directFolderSortNanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                        since: folderStart,
                        through: folderEnd
                    ),
                    keyDerivationNanoseconds: projected.keyNanoseconds,
                    projectionAssemblyNanoseconds: projected.assemblyNanoseconds,
                    projectedFileSortNanoseconds: projected.sortNanoseconds,
                    projectionMappingNanoseconds: projected.mappingNanoseconds,
                    directFileComparatorCalls: directFileComparatorCalls,
                    projectedFileComparatorCalls: projectedFileComparatorCalls,
                    folderComparatorCalls: folderComparatorCalls,
                    directAndProjectedOrdersMatch: ordersMatch,
                    firstMismatchIndex: mismatchIndex
                ))
            }

            return WorkspaceCatalogSortAttributionProbe(
                status: .completed,
                sourceFileCount: sourceFiles.count,
                sourceFolderCount: sourceFolders.count,
                samples: samples,
                directAndProjectedOrdersMatch: allOrdersMatch,
                firstMismatchIndex: firstMismatchIndex,
                orderedFileIDs: orderedFileIDs
            )
        }
    #endif

    package func searchCatalogAccess(
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        requirement: WorkspaceSearchCatalogAccessRequirement = .recordsAndPathIndexes
    ) -> WorkspaceSearchCatalogAccess {
        let availability = rootScopeAvailability(rootScope)
        guard availability == .available else {
            return .unavailable(availability)
        }
        return .available(searchCatalogSnapshot(rootScope: rootScope, requirement: requirement))
    }

    package func searchCatalogSnapshot(
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        requirement: WorkspaceSearchCatalogAccessRequirement = .recordsAndPathIndexes
    ) -> WorkspaceSearchCatalogSnapshot {
        let catalogSnapshotState = EditFlowPerf.begin(EditFlowPerf.Stage.Search.catalogSnapshot)
        if rootsForPathLookupIgnoringPublishedAuthority(scope: rootScope).contains(where: {
            !publishedSeededAuthorityIsQueryable(rootID: $0.id)
        }) {
            searchCatalogSnapshotsByScope.removeValue(forKey: rootScope)
        }
        let validationToken = searchCatalogSnapshotValidationToken(scope: rootScope)
        if var cached = searchCatalogSnapshotsByScope[rootScope] {
            if cached.validationToken == validationToken {
                if cached.capability.satisfies(requirement) {
                    cached.lastAccessSequence = nextSearchCatalogAccessSequence()
                    searchCatalogSnapshotsByScope[rootScope] = cached
                    EditFlowPerf.end(
                        EditFlowPerf.Stage.Search.catalogSnapshot,
                        catalogSnapshotState,
                        EditFlowPerf.Dimensions(
                            fileCount: cached.snapshot.diagnostics.fileCount,
                            cacheHit: true,
                            rootCount: cached.snapshot.diagnostics.rootCount,
                            folderCount: cached.snapshot.diagnostics.folderCount
                        )
                    )
                    return requirement.requiresPathIndexes
                        ? cached.snapshot
                        : cached.snapshot.recordsOnlyProjection()
                }
            } else {
                searchCatalogSnapshotsByScope.removeValue(forKey: rootScope)
            }
        }
        #if DEBUG
            let rebuildStart = WorkspaceFileSearchDebugTiming.now()
            let catalogBuildObserver = WorkspaceFileSearchCatalogBuildObserver()
        #endif
        let roots = rootsForPathLookup(scope: rootScope)
        let generation = scopedSnapshotGeneration(scope: rootScope, validationToken: validationToken)
        var shouldCacheSnapshot = false
        var leasedShardIdentitiesByRootID: [UUID: ObjectIdentifier] = [:]
        let snapshot: WorkspaceSearchCatalogSnapshot
        #if DEBUG
            let preparedShards = WorkspaceFileSearchDebugContext.$catalogBuildObserver.withValue(
                catalogBuildObserver
            ) {
                prepareAndPublishRootCatalogShardBatch(for: roots, requirement: requirement)
            }
        #else
            let preparedShards = prepareAndPublishRootCatalogShardBatch(for: roots, requirement: requirement)
        #endif
        if let preparedBatch = preparedShards {
            let shards = preparedBatch.shards
            var composedSnapshot = composeSearchCatalogSnapshot(
                rootScope: rootScope,
                generation: generation,
                roots: roots,
                shards: shards,
                requirement: requirement
            )
            shouldCacheSnapshot = preparedBatch.isFullyPublished
            if preparedBatch.isFullyPublished {
                leasedShardIdentitiesByRootID = Dictionary(
                    uniqueKeysWithValues: shards.map { ($0.key.rootID, ObjectIdentifier($0)) }
                )
            }
            #if DEBUG
                if isCatalogShardShadowValidationEnabled {
                    let authoritativeSnapshot = buildAuthoritativeSearchCatalogSnapshot(
                        rootScope: rootScope,
                        generation: generation,
                        roots: roots,
                        requirement: .recordsOnly
                    )
                    let composedBytes = catalogShadowBytes(composedSnapshot)
                    let authoritativeBytes = catalogShadowBytes(authoritativeSnapshot)
                    let shadowMatches = composedBytes == authoritativeBytes
                    recordRootCatalogShardShadowComparison(
                        matched: shadowMatches,
                        byteCount: authoritativeBytes.count
                    )
                    if !shadowMatches {
                        for shard in shards {
                            recordRootCatalogShardFallback(
                                rootID: shard.key.rootID,
                                lifetimeID: shard.key.lifetimeID,
                                reason: .shadowValidationMismatch
                            )
                        }
                        assertionFailure("Root catalog shard composition diverged from the authoritative full rebuild")
                        composedSnapshot = buildAuthoritativeSearchCatalogSnapshot(
                            rootScope: rootScope,
                            generation: generation,
                            roots: roots,
                            requirement: requirement
                        )
                        shouldCacheSnapshot = false
                    }
                }
            #endif
            snapshot = composedSnapshot
        } else {
            #if DEBUG
                snapshot = WorkspaceFileSearchDebugContext.$catalogBuildObserver.withValue(
                    catalogBuildObserver
                ) {
                    buildAuthoritativeSearchCatalogSnapshot(
                        rootScope: rootScope,
                        generation: generation,
                        roots: roots,
                        requirement: requirement
                    )
                }
            #else
                snapshot = buildAuthoritativeSearchCatalogSnapshot(
                    rootScope: rootScope,
                    generation: generation,
                    roots: roots,
                    requirement: requirement
                )
            #endif
        }
        EditFlowPerf.end(
            EditFlowPerf.Stage.Search.catalogSnapshot,
            catalogSnapshotState,
            EditFlowPerf.Dimensions(
                fileCount: snapshot.diagnostics.fileCount,
                cacheHit: false,
                rootCount: snapshot.diagnostics.rootCount,
                folderCount: snapshot.diagnostics.folderCount
            )
        )
        if shouldCacheSnapshot {
            cacheSearchCatalogSnapshot(
                snapshot,
                validationToken: validationToken,
                capability: requirement,
                scope: rootScope,
                leasedShardIdentitiesByRootID: leasedShardIdentitiesByRootID
            )
        }
        #if DEBUG
            let rebuildEnd = WorkspaceFileSearchDebugTiming.now()
            let phaseNanoseconds = catalogBuildObserver.snapshot()
            let filterMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(phaseNanoseconds.filterNanoseconds)
            let sortMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(phaseNanoseconds.sortNanoseconds)
            let fileSortMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                phaseNanoseconds.fileSortNanoseconds
            )
            let folderSortMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                phaseNanoseconds.folderSortNanoseconds
            )
            let sortResidualMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                phaseNanoseconds.sortResidualNanoseconds
            )
            let sortReconciliationDeltaMicroseconds =
                phaseNanoseconds.sortReconciliationDeltaNanoseconds / 1000
            let materializationMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                phaseNanoseconds.materializationNanoseconds
            )
            let pathIndexKeyMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                phaseNanoseconds.pathIndexKeyNanoseconds
            )
            let pathIndexConstructionMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                phaseNanoseconds.pathIndexConstructionNanoseconds
            )
            let totalMicroseconds = WorkspaceFileSearchDebugTiming.microseconds(
                WorkspaceFileSearchDebugTiming.elapsed(since: rebuildStart, through: rebuildEnd)
            )
            let classifiedMicroseconds = filterMicroseconds &+ sortMicroseconds &+ materializationMicroseconds
                &+ pathIndexKeyMicroseconds &+ pathIndexConstructionMicroseconds
            let compositionCacheResidualMicroseconds = totalMicroseconds >= classifiedMicroseconds
                ? totalMicroseconds - classifiedMicroseconds
                : 0
            let catalogPhases = WorkspaceFileSearchPhaseSnapshot.Catalog(
                rebuildCount: 1,
                filterMicroseconds: filterMicroseconds,
                sortMicroseconds: sortMicroseconds,
                fileSortMicroseconds: fileSortMicroseconds,
                folderSortMicroseconds: folderSortMicroseconds,
                sortResidualMicroseconds: sortResidualMicroseconds,
                sortReconciliationDeltaMicroseconds: sortReconciliationDeltaMicroseconds,
                sortInvocationCount: phaseNanoseconds.sortInvocationCount,
                sortFileInputCount: phaseNanoseconds.sortFileInputCount,
                sortFolderInputCount: phaseNanoseconds.sortFolderInputCount,
                materializationMicroseconds: materializationMicroseconds,
                pathIndexKeyMicroseconds: pathIndexKeyMicroseconds,
                pathIndexConstructionMicroseconds: pathIndexConstructionMicroseconds,
                compositionCacheResidualMicroseconds: compositionCacheResidualMicroseconds,
                totalMicroseconds: totalMicroseconds,
                fileCount: snapshot.files.count,
                rootCount: roots.count
            )
            recordCatalogRebuild(
                filterMicroseconds: filterMicroseconds,
                sortMicroseconds: sortMicroseconds,
                fileSortMicroseconds: fileSortMicroseconds,
                folderSortMicroseconds: folderSortMicroseconds,
                sortResidualMicroseconds: sortResidualMicroseconds,
                sortReconciliationDeltaMicroseconds: sortReconciliationDeltaMicroseconds,
                sortInvocationCount: phaseNanoseconds.sortInvocationCount,
                sortFileInputCount: phaseNanoseconds.sortFileInputCount,
                sortFolderInputCount: phaseNanoseconds.sortFolderInputCount,
                materializationMicroseconds: materializationMicroseconds,
                pathIndexKeyMicroseconds: pathIndexKeyMicroseconds,
                pathIndexConstructionMicroseconds: pathIndexConstructionMicroseconds,
                compositionCacheResidualMicroseconds: compositionCacheResidualMicroseconds,
                totalMicroseconds: totalMicroseconds,
                fileCount: snapshot.files.count,
                rootCount: roots.count
            )
            WorkspaceFileSearchDebugContext.collector?.recordCatalogRebuild(catalogPhases)
        #endif
        return snapshot
    }

    func prepareAndPublishRootCatalogShardBatch(
        for roots: [WorkspaceRootRecord],
        requirement: WorkspaceSearchCatalogAccessRequirement
    ) -> PreparedRootCatalogShardBatch? {
        var keysByRootID: [UUID: RootCatalogShardKey] = [:]
        keysByRootID.reserveCapacity(roots.count)
        var rootsNeedingAuthoritativeBuild: [(root: WorkspaceRootRecord, key: RootCatalogShardKey)] = []
        var rootsNeedingPromotion: [(root: WorkspaceRootRecord, key: RootCatalogShardKey, shard: RootCatalogShard)] = []
        rootsNeedingAuthoritativeBuild.reserveCapacity(roots.count)
        rootsNeedingPromotion.reserveCapacity(roots.count)

        for root in roots {
            guard let key = rootCatalogShardKey(for: root) else { return nil }
            keysByRootID[root.id] = key
            guard let published = publishedRootCatalogShardsByRootID[root.id], published.key == key else {
                rootsNeedingAuthoritativeBuild.append((root, key))
                continue
            }
            if requirement.requiresPathIndexes, published.pathSearchIndex == nil {
                rootsNeedingPromotion.append((root, key, published))
            }
        }

        // Handle retention-capped roots individually so one capped root never forces
        // uncached full-root rebuilds of healthy unchanged sibling roots.
        var cappedRootIDs = Set<UUID>()
        var publishableAuthoritativeBuilds: [(root: WorkspaceRootRecord, key: RootCatalogShardKey)] = []
        var ephemeralAuthoritativeBuilds: [(root: WorkspaceRootRecord, key: RootCatalogShardKey)] = []
        for candidate in rootsNeedingAuthoritativeBuild {
            if canPublishAnotherRootCatalogShard(rootID: candidate.root.id) {
                publishableAuthoritativeBuilds.append(candidate)
            } else {
                #if DEBUG
                    recordRootCatalogShardFallback(
                        rootID: candidate.root.id,
                        lifetimeID: candidate.key.lifetimeID,
                        reason: .retentionBoundary
                    )
                #endif
                markRootCatalogShardDirty(
                    rootID: candidate.root.id,
                    lifetimeID: candidate.key.lifetimeID,
                    lastAppliedIndexGeneration: appliedIndexGenerationsByRootID[candidate.root.id] ?? 0,
                    capability: rootCatalogShardDeltaStatesByRootID[candidate.root.id]?.capability ?? .recordsOnly
                )
                publishedRootCatalogShardsByRootID.removeValue(forKey: candidate.root.id)
                cappedRootIDs.insert(candidate.root.id)
                ephemeralAuthoritativeBuilds.append(candidate)
            }
        }

        var publishablePromotions: [(root: WorkspaceRootRecord, key: RootCatalogShardKey, shard: RootCatalogShard)] = []
        var ephemeralPromotions: [(root: WorkspaceRootRecord, key: RootCatalogShardKey, shard: RootCatalogShard)] = []
        for candidate in rootsNeedingPromotion {
            if canPublishAnotherRootCatalogShard(rootID: candidate.root.id) {
                publishablePromotions.append(candidate)
            } else {
                #if DEBUG
                    recordRootCatalogShardFallback(
                        rootID: candidate.root.id,
                        lifetimeID: candidate.key.lifetimeID,
                        reason: .retentionBoundary
                    )
                #endif
                cappedRootIDs.insert(candidate.root.id)
                ephemeralPromotions.append(candidate)
            }
        }

        // Build the complete publishable replacement batch privately; the actor publishes it with one assignment below.
        var newlyBuiltShardsByRootID: [UUID: (shard: RootCatalogShard, kind: RootCatalogShardBuildKind)] = [:]
        newlyBuiltShardsByRootID.reserveCapacity(
            publishableAuthoritativeBuilds.count + publishablePromotions.count
        )
        for candidate in publishableAuthoritativeBuilds {
            let appliedIndexGeneration = appliedIndexGenerationsByRootID[candidate.root.id] ?? 0
            let savedCapability = rootCatalogShardDeltaStatesByRootID[candidate.root.id].flatMap { state in
                state.lifetimeID == candidate.key.lifetimeID ? state.capability : nil
            }
            let buildRequirement = if let savedCapability, savedCapability.satisfies(requirement) {
                savedCapability
            } else {
                requirement
            }
            let shard = buildAuthoritativeRootCatalogShard(
                root: candidate.root,
                key: candidate.key,
                appliedIndexGeneration: appliedIndexGeneration,
                requirement: buildRequirement
            )
            newlyBuiltShardsByRootID[candidate.root.id] = (shard, .authoritative)
        }
        for candidate in publishablePromotions {
            let promoted = RootCatalogShard(
                key: candidate.shard.key,
                root: candidate.shard.root,
                files: candidate.shard.files,
                precomputedProjectionFiles: candidate.shard.projectionFiles,
                precomputedProjectionFileIndexByID: candidate.shard.projectionFileIndexByID,
                folders: candidate.shard.folders,
                entries: candidate.shard.entries,
                pathSearchIndex: makeRootPathSearchIndex(
                    key: candidate.shard.key,
                    root: candidate.shard.root,
                    entries: candidate.shard.entries
                ),
                appliedIndexGeneration: candidate.shard.appliedIndexGeneration
            )
            newlyBuiltShardsByRootID[candidate.root.id] = (promoted, .promotion)
        }

        var ephemeralShardsByRootID: [UUID: RootCatalogShard] = [:]
        ephemeralShardsByRootID.reserveCapacity(
            ephemeralAuthoritativeBuilds.count + ephemeralPromotions.count
        )
        for candidate in ephemeralAuthoritativeBuilds {
            let appliedIndexGeneration = appliedIndexGenerationsByRootID[candidate.root.id] ?? 0
            ephemeralShardsByRootID[candidate.root.id] = buildAuthoritativeRootCatalogShard(
                root: candidate.root,
                key: candidate.key,
                appliedIndexGeneration: appliedIndexGeneration,
                requirement: requirement
            )
        }
        for candidate in ephemeralPromotions {
            ephemeralShardsByRootID[candidate.root.id] = RootCatalogShard(
                key: candidate.shard.key,
                root: candidate.shard.root,
                files: candidate.shard.files,
                precomputedProjectionFiles: candidate.shard.projectionFiles,
                precomputedProjectionFileIndexByID: candidate.shard.projectionFileIndexByID,
                folders: candidate.shard.folders,
                entries: candidate.shard.entries,
                pathSearchIndex: makeRootPathSearchIndex(
                    key: candidate.shard.key,
                    root: candidate.shard.root,
                    entries: candidate.shard.entries
                ),
                appliedIndexGeneration: candidate.shard.appliedIndexGeneration
            )
        }

        var publication = publishedRootCatalogShardsByRootID
        publication.reserveCapacity(max(publication.count, roots.count))
        var resolvedShards: [RootCatalogShard] = []
        resolvedShards.reserveCapacity(roots.count)
        for root in roots {
            guard let key = keysByRootID[root.id] else { return nil }
            if let newlyBuilt = newlyBuiltShardsByRootID[root.id]?.shard {
                publication[root.id] = newlyBuilt
                resolvedShards.append(newlyBuilt)
            } else if let ephemeral = ephemeralShardsByRootID[root.id] {
                resolvedShards.append(ephemeral)
            } else if let retained = publishedRootCatalogShardsByRootID[root.id], retained.key == key,
                      !requirement.requiresPathIndexes || retained.pathSearchIndex != nil
            {
                publication[root.id] = retained
                resolvedShards.append(retained)
            } else {
                return nil
            }
        }

        if !newlyBuiltShardsByRootID.isEmpty {
            publishedRootCatalogShardsByRootID = publication
            for built in newlyBuiltShardsByRootID.values {
                switch built.kind {
                case .authoritative, .promotion:
                    rootCatalogShardDeltaStatesByRootID[built.shard.key.rootID] = RootCatalogShardDeltaState(
                        lifetimeID: built.shard.key.lifetimeID,
                        lastAppliedIndexGeneration: built.shard.appliedIndexGeneration,
                        isDirty: false,
                        capability: built.shard.pathSearchIndex == nil ? .recordsOnly : .recordsAndPathIndexes
                    )
                case .patch:
                    break
                }
                registerPublishedRootCatalogShard(built.shard, kind: built.kind)
            }
        }
        return PreparedRootCatalogShardBatch(
            shards: resolvedShards,
            isFullyPublished: cappedRootIDs.isEmpty
        )
    }

    func rootCatalogShardKey(for root: WorkspaceRootRecord) -> RootCatalogShardKey? {
        guard let state = rootStatesByID[root.id],
              let loadConfiguration = rootLoadConfigurationsByPath[root.standardizedFullPath]
        else { return nil }
        return RootCatalogShardKey(
            canonicalConfigurationIdentity: RootCatalogCanonicalConfigurationIdentity(
                canonicalPath: root.standardizedFullPath,
                loadConfiguration: loadConfiguration
            ),
            rootID: root.id,
            lifetimeID: state.lifetimeID,
            topologyGeneration: catalogGenerationsByRootID[root.id] ?? 0
        )
    }

    func buildAuthoritativeRootCatalogShard(
        root: WorkspaceRootRecord,
        key: RootCatalogShardKey,
        appliedIndexGeneration: UInt64,
        requirement: WorkspaceSearchCatalogAccessRequirement
    ) -> RootCatalogShard {
        Self.makeAuthoritativeRootCatalogShard(
            root: root,
            key: key,
            components: buildAuthoritativeCatalogComponents(roots: [root]),
            appliedIndexGeneration: appliedIndexGeneration,
            makePathIndex: { entries in
                requirement.requiresPathIndexes
                    ? makeRootPathSearchIndex(key: key, root: root, entries: entries)
                    : nil
            }
        )
    }

    static func makeAuthoritativeRootCatalogShard(
        root: WorkspaceRootRecord,
        key: RootCatalogShardKey,
        components: AuthoritativeCatalogComponents,
        appliedIndexGeneration: UInt64,
        makePathIndex: ([WorkspaceSearchCatalogEntry]) -> WorkspaceSearchRootPathIndex?
    ) -> RootCatalogShard {
        RootCatalogShard(
            key: key,
            root: root,
            files: components.files,
            folders: components.folders,
            entries: components.entries,
            pathSearchIndex: makePathIndex(components.entries),
            appliedIndexGeneration: appliedIndexGeneration
        )
    }

    func makeRootPathSearchIndex(
        key: RootCatalogShardKey,
        root: WorkspaceRootRecord,
        entries: [WorkspaceSearchCatalogEntry]
    ) -> WorkspaceSearchRootPathIndex {
        #if DEBUG
            let keyStart = WorkspaceFileSearchDebugTiming.now()
        #endif
        let identity = WorkspaceSearchRootPathIndexIdentity(
            rootID: key.rootID,
            lifetimeID: key.lifetimeID,
            topologyGeneration: key.topologyGeneration
        )
        #if DEBUG
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordPathIndexKey(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: keyStart,
                    through: WorkspaceFileSearchDebugTiming.now()
                )
            )
            let constructionStart = WorkspaceFileSearchDebugTiming.now()
        #endif
        let shadowControl = rootSeedSearchShadowControl(key: key, root: root)
        let index = WorkspaceSearchRootPathIndex(
            identity: identity,
            rootPath: root.standardizedFullPath,
            entries: entries,
            shadowControl: shadowControl
        )
        #if DEBUG
            WorkspaceFileSearchDebugContext.catalogBuildObserver?.recordPathIndexConstruction(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: constructionStart,
                    through: WorkspaceFileSearchDebugTiming.now()
                )
            )
        #endif
        return index
    }

    func installRootSeedSearchShadow(_ preparation: WorkspaceRootSeedShadowPreparation) {
        let scope = preparation.scope
        let lifetimeKey = SessionWorktreeRootLifetimeKey(rootID: scope.rootID, lifetimeID: scope.lifetimeID)
        guard installedSessionWorktreeOwnershipTokenByOwnerID[scope.token.ownerID] == scope.token,
              latestSessionWorktreeOwnershipGenerationByOwnerID[scope.token.ownerID] == scope.token.generation,
              let record = sessionWorktreeOwnershipRecordsByToken[scope.token],
              record.bindingFingerprint == scope.bindingFingerprint,
              record.roots.contains(where: {
                  $0.rootID == scope.rootID
                      && $0.lifetimeID == scope.lifetimeID
                      && $0.standardizedPhysicalPath == scope.standardizedPhysicalPath
              }),
              sessionWorktreeOwnershipTokensByRootLifetime[lifetimeKey] == Set([scope.token]),
              let state = rootStatesByID[scope.rootID],
              state.lifetimeID == scope.lifetimeID,
              state.root.standardizedFullPath == scope.standardizedPhysicalPath,
              catalogGenerationsByRootID[scope.rootID] == scope.catalogGeneration,
              appliedIndexGenerationsByRootID[scope.rootID] == scope.appliedIndexGeneration
        else {
            WorkspaceContextStartupInstrumentation.recordShadowFallback(.ownerSuperseded)
            return
        }
        let entries = buildAuthoritativeCatalogComponents(roots: [state.root]).entries
        guard let projection = WorkspaceProjectedPathSearchIndex(
            snapshot: preparation.snapshot,
            planHandle: preparation.planHandle,
            additionalChangedRelativePaths: .empty,
            root: state.root,
            authoritativeEntries: entries
        ) else {
            WorkspaceContextStartupInstrumentation.recordShadowFallback(.projectedSearchMismatch)
            return
        }
        invalidateRootSeedSearchShadow(rootID: scope.rootID)
        let control = WorkspaceProjectedPathSearchShadowControl(scope: scope, projection: projection)
        rootSeedSearchShadowsByRootID[scope.rootID] = RootSeedSearchShadow(
            scope: scope,
            control: control
        )
    }

    func rootSeedSearchShadowControl(
        key: RootCatalogShardKey,
        root: WorkspaceRootRecord
    ) -> WorkspaceProjectedPathSearchShadowControl? {
        guard let shadow = rootSeedSearchShadowsByRootID[root.id] else { return nil }
        let scope = shadow.scope
        let lifetimeKey = SessionWorktreeRootLifetimeKey(rootID: scope.rootID, lifetimeID: scope.lifetimeID)
        guard shadow.control.isActive,
              scope.rootID == key.rootID,
              scope.lifetimeID == key.lifetimeID,
              scope.catalogGeneration == key.topologyGeneration,
              scope.standardizedPhysicalPath == root.standardizedFullPath,
              appliedIndexGenerationsByRootID[root.id] == scope.appliedIndexGeneration,
              installedSessionWorktreeOwnershipTokenByOwnerID[scope.token.ownerID] == scope.token,
              latestSessionWorktreeOwnershipGenerationByOwnerID[scope.token.ownerID] == scope.token.generation,
              sessionWorktreeOwnershipTokensByRootLifetime[lifetimeKey] == Set([scope.token])
        else {
            invalidateRootSeedSearchShadow(rootID: root.id)
            return nil
        }
        return shadow.control
    }

    func invalidateRootSeedSearchShadow(rootID: UUID) {
        rootSeedSearchShadowsByRootID.removeValue(forKey: rootID)?.control.invalidate()
    }

    func retainPublishedRootCatalogShard(_ shard: RootCatalogShard) {
        rootCatalogShardWeakReferencesByRootID[shard.key.rootID, default: []]
            .append(WeakRootCatalogShardReference(shard))
        #if DEBUG
            let liveCount = liveRootCatalogShardCount(rootID: shard.key.rootID)
            rootCatalogShardMaxLiveGenerationCountsByRootID[shard.key.rootID] = max(
                rootCatalogShardMaxLiveGenerationCountsByRootID[shard.key.rootID] ?? 0,
                liveCount
            )
        #endif
    }

    func registerPublishedRootCatalogShard(
        _ shard: RootCatalogShard,
        kind: RootCatalogShardBuildKind
    ) {
        retainPublishedRootCatalogShard(shard)
        #if DEBUG
            rootCatalogShardBuildCountsByRootID[shard.key.rootID, default: 0] += 1
            switch kind {
            case .patch:
                rootCatalogShardPatchCountsByRootID[shard.key.rootID, default: 0] += 1
            case .authoritative:
                rootCatalogShardAuthoritativeRebuildCountsByRootID[shard.key.rootID, default: 0] += 1
            case .promotion:
                break
            }
            switch shard.pathSearchIndex?.buildKind {
            case .full:
                rootCatalogShardFullPathIndexBuildCountsByRootID[shard.key.rootID, default: 0] += 1
            case .overlay:
                rootCatalogShardOverlayPathIndexBuildCountsByRootID[shard.key.rootID, default: 0] += 1
            case .projectedReuse:
                rootCatalogShardOverlayPathIndexBuildCountsByRootID[shard.key.rootID, default: 0] += 1
            case .reused, nil:
                break
            }
        #endif
    }

    func liveRootCatalogShards(rootID: UUID) -> [RootCatalogShard] {
        let live = (rootCatalogShardWeakReferencesByRootID[rootID] ?? []).compactMap(\.shard)
        if live.isEmpty {
            rootCatalogShardWeakReferencesByRootID.removeValue(forKey: rootID)
        } else {
            rootCatalogShardWeakReferencesByRootID[rootID] = live.map(WeakRootCatalogShardReference.init)
        }
        return live
    }

    func liveRootCatalogShardCount(rootID: UUID) -> Int {
        // Do not materialize a strong array here: it would keep cache-owned shards alive
        // across the eviction and recount that admission performs below.
        rootCatalogShardWeakReferencesByRootID[rootID]?.removeAll { $0.shard == nil }
        let count = rootCatalogShardWeakReferencesByRootID[rootID]?.count ?? 0
        if count == 0 {
            rootCatalogShardWeakReferencesByRootID.removeValue(forKey: rootID)
        }
        return count
    }

    func reclaimCacheOwnedRootCatalogShardPins(rootID: UUID) {
        let publishedIdentity = publishedRootCatalogShardsByRootID[rootID].map(ObjectIdentifier.init)
        let scopes = Set(searchCatalogSnapshotsByScope.compactMap { scope, entry in
            guard let leasedIdentity = entry.leasedShardIdentitiesByRootID[rootID],
                  leasedIdentity != publishedIdentity
            else { return nil as WorkspaceLookupRootScope? }
            return scope
        })
        guard !scopes.isEmpty else { return }
        // Modification-only patches leave scope tokens valid, but their cached leases can
        // pin older shard objects indefinitely. Drop only those cache-owned pins; a cache
        // entry holding the current publication cannot free an old generation.
        evictSearchCatalogSnapshots(
            scopes: scopes,
            reasons: [.shardRetentionReclaim],
            affectedRootIDs: [rootID]
        )
    }

    func canPublishAnotherRootCatalogShard(rootID: UUID) -> Bool {
        if liveRootCatalogShardCount(rootID: rootID) >= Self.maxLiveRootCatalogShardGenerationsPerRoot {
            reclaimCacheOwnedRootCatalogShardPins(rootID: rootID)
        }
        let liveCount = liveRootCatalogShardCount(rootID: rootID)
        guard liveCount < Self.maxLiveRootCatalogShardGenerationsPerRoot else {
            #if DEBUG
                rootCatalogShardBackstopCountsByRootID[rootID, default: 0] += 1
                rootCatalogShardMaxLiveGenerationCountsByRootID[rootID] = max(
                    rootCatalogShardMaxLiveGenerationCountsByRootID[rootID] ?? 0,
                    liveCount
                )
            #endif
            return false
        }
        return true
    }

    func retagPublishedRootCatalogShardForProjectionNeutralGeneration(
        root: WorkspaceRootRecord,
        materializedFileID: UUID
    ) {
        // The topology authority advanced, so any one-shot seeded shadow is no longer current.
        invalidateRootSeedSearchShadow(rootID: root.id)

        guard managedOnlyFileIDs.contains(materializedFileID),
              let state = rootStatesByID[root.id],
              state.root.standardizedFullPath == root.standardizedFullPath,
              let currentKey = rootCatalogShardKey(for: state.root),
              let previousShard = publishedRootCatalogShardsByRootID[root.id],
              let deltaState = rootCatalogShardDeltaStatesByRootID[root.id],
              deltaState.lifetimeID == state.lifetimeID,
              !deltaState.isDirty,
              previousShard.key.rootID == root.id,
              previousShard.key.lifetimeID == state.lifetimeID,
              previousShard.root.id == root.id,
              previousShard.root.standardizedFullPath == root.standardizedFullPath,
              previousShard.key.canonicalConfigurationIdentity == currentKey.canonicalConfigurationIdentity,
              previousShard.key.topologyGeneration != UInt64.max,
              currentKey.topologyGeneration == previousShard.key.topologyGeneration + 1,
              previousShard.appliedIndexGeneration == deltaState.lastAppliedIndexGeneration,
              appliedIndexGenerationsByRootID[root.id] == deltaState.lastAppliedIndexGeneration,
              canPublishAnotherRootCatalogShard(rootID: root.id)
        else {
            // Leave the stale publication intact. The next snapshot or applied batch will
            // conservatively replace it from current authority.
            return
        }

        let retaggedShard = RootCatalogShard(
            projectionNeutralRetagging: previousShard,
            key: currentKey,
            root: state.root
        )
        var publication = publishedRootCatalogShardsByRootID
        publication[root.id] = retaggedShard
        publishedRootCatalogShardsByRootID = publication
        retainPublishedRootCatalogShard(retaggedShard)
    }

    func applyAppliedIndexEventToRootCatalogShard(_ event: WorkspaceAppliedIndexBatchEvent) {
        // Any post-initialization filesystem publication invalidates the one-shot shadow plan.
        invalidateRootSeedSearchShadow(rootID: event.rootID)
        if event.isRootUnload {
            publishedRootCatalogShardsByRootID.removeValue(forKey: event.rootID)
            rootCatalogShardDeltaStatesByRootID.removeValue(forKey: event.rootID)
            return
        }

        guard let state = rootStatesByID[event.rootID],
              state.root.standardizedFullPath == StandardizedPath.absolute(event.rootPath),
              let currentKey = rootCatalogShardKey(for: state.root)
        else {
            publishedRootCatalogShardsByRootID.removeValue(forKey: event.rootID)
            rootCatalogShardDeltaStatesByRootID.removeValue(forKey: event.rootID)
            return
        }

        guard let previousShard = publishedRootCatalogShardsByRootID[event.rootID] else {
            guard let deltaState = rootCatalogShardDeltaStatesByRootID[event.rootID],
                  deltaState.lifetimeID == state.lifetimeID
            else {
                // The actor's authoritative records and generations already include this batch.
                // Keep catalog publication fully lazy until a caller requests a catalog capability.
                return
            }
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: deltaState.isDirty ? .retentionBoundary : .missingReusableShard
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: deltaState.capability
            )
            return
        }
        let fallbackRequirement: WorkspaceSearchCatalogAccessRequirement = previousShard.pathSearchIndex == nil
            ? .recordsOnly
            : .recordsAndPathIndexes
        let deltaState = rootCatalogShardDeltaStatesByRootID[event.rootID] ?? RootCatalogShardDeltaState(
            lifetimeID: previousShard.key.lifetimeID,
            lastAppliedIndexGeneration: previousShard.appliedIndexGeneration,
            isDirty: false,
            capability: fallbackRequirement
        )
        guard deltaState.lifetimeID == state.lifetimeID,
              previousShard.key.lifetimeID == state.lifetimeID,
              previousShard.key.rootID == event.rootID,
              previousShard.key.canonicalConfigurationIdentity == currentKey.canonicalConfigurationIdentity
        else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .unsafeOrAmbiguousBatch
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        if deltaState.isDirty {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .retentionBoundary
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        if event.requiresFullResync {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .fullResync
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        if deltaState.lastAppliedIndexGeneration == UInt64.max || event.generation == 0 {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .generationGap
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        guard event.generation == deltaState.lastAppliedIndexGeneration + 1 else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .generationGap
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }

        let hasTopologyMutation = !event.upsertedFiles.isEmpty
            || !event.upsertedFolders.isEmpty
            || !event.removedFileIDs.isEmpty
            || !event.removedFolderIDs.isEmpty
            || !event.removedFilePaths.isEmpty
            || !event.removedFolderPaths.isEmpty
        let expectedTopologyGeneration: UInt64
        if hasTopologyMutation {
            guard previousShard.key.topologyGeneration != UInt64.max else {
                #if DEBUG
                    recordRootCatalogShardFallback(
                        rootID: event.rootID,
                        lifetimeID: state.lifetimeID,
                        reason: .generationGap
                    )
                #endif
                rebuildRootCatalogShardAuthoritatively(
                    root: state.root,
                    key: currentKey,
                    appliedIndexGeneration: event.generation,
                    requirement: fallbackRequirement
                )
                return
            }
            expectedTopologyGeneration = previousShard.key.topologyGeneration + 1
        } else {
            expectedTopologyGeneration = previousShard.key.topologyGeneration
        }
        guard currentKey.topologyGeneration == expectedTopologyGeneration else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .unsafeOrAmbiguousBatch
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        let isEmptyEvent = !hasTopologyMutation
            && event.modifiedFileIDs.isEmpty
            && event.modifiedFolderIDs.isEmpty
        if isEmptyEvent {
            guard canPublishAnotherRootCatalogShard(rootID: event.rootID) else {
                #if DEBUG
                    recordRootCatalogShardFallback(
                        rootID: event.rootID,
                        lifetimeID: state.lifetimeID,
                        reason: .retentionBoundary
                    )
                #endif
                markRootCatalogShardDirty(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    lastAppliedIndexGeneration: event.generation,
                    capability: fallbackRequirement
                )
                publishedRootCatalogShardsByRootID.removeValue(forKey: event.rootID)
                return
            }
            let retaggedShard = RootCatalogShard(
                zeroMutationRetagging: previousShard,
                key: currentKey,
                root: state.root,
                appliedIndexGeneration: event.generation
            )
            var publication = publishedRootCatalogShardsByRootID
            publication[event.rootID] = retaggedShard
            publishedRootCatalogShardsByRootID = publication
            rootCatalogShardDeltaStatesByRootID[event.rootID] = RootCatalogShardDeltaState(
                lifetimeID: state.lifetimeID,
                lastAppliedIndexGeneration: event.generation,
                isDirty: false,
                capability: fallbackRequirement
            )
            registerPublishedRootCatalogShard(retaggedShard, kind: .patch)
            return
        }

        guard let builderOutput = buildRootCatalogShardPatch(event: event, previousShard: previousShard) else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .patchApplicationBackstop
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        guard builderOutput.logicalMutationCount <= Self.maxRootCatalogShardPatchLogicalMutationCount else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .patchThresholdExceeded
                )
            #endif
            rebuildRootCatalogShardAuthoritatively(
                root: state.root,
                key: currentKey,
                appliedIndexGeneration: event.generation,
                requirement: fallbackRequirement
            )
            return
        }
        guard canPublishAnotherRootCatalogShard(rootID: event.rootID) else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: event.rootID,
                    lifetimeID: state.lifetimeID,
                    reason: .retentionBoundary
                )
            #endif
            markRootCatalogShardDirty(
                rootID: event.rootID,
                lifetimeID: state.lifetimeID,
                lastAppliedIndexGeneration: event.generation,
                capability: fallbackRequirement
            )
            publishedRootCatalogShardsByRootID.removeValue(forKey: event.rootID)
            return
        }

        let patchedShard: RootCatalogShard
        if builderOutput.logicalMutationCount == 0 {
            patchedShard = RootCatalogShard(
                zeroMutationRetagging: previousShard,
                key: currentKey,
                root: state.root,
                appliedIndexGeneration: event.generation
            )
        } else {
            #if DEBUG
                let indexPolicy = pathSearchCompactionPolicyForTesting
            #else
                let indexPolicy = WorkspacePathSearchCompactionPolicy.production
            #endif
            patchedShard = Self.makePatchedRootCatalogShard(
                root: state.root,
                key: currentKey,
                builderOutput: builderOutput,
                previousPathSearchIndex: previousShard.pathSearchIndex,
                appliedIndexGeneration: event.generation,
                pathIndexPolicy: indexPolicy
            )
        }
        var publication = publishedRootCatalogShardsByRootID
        publication[event.rootID] = patchedShard
        publishedRootCatalogShardsByRootID = publication
        rootCatalogShardDeltaStatesByRootID[event.rootID] = RootCatalogShardDeltaState(
            lifetimeID: state.lifetimeID,
            lastAppliedIndexGeneration: event.generation,
            isDirty: false,
            capability: fallbackRequirement
        )
        registerPublishedRootCatalogShard(patchedShard, kind: .patch)
    }

    static func makePatchedRootCatalogShard(
        root: WorkspaceRootRecord,
        key: RootCatalogShardKey,
        builderOutput: RootCatalogShardBuilderOutput,
        previousPathSearchIndex: WorkspaceSearchRootPathIndex?,
        appliedIndexGeneration: UInt64,
        pathIndexPolicy: WorkspacePathSearchCompactionPolicy = .production
    ) -> RootCatalogShard {
        let patchedEntries = builderOutput.files.map { WorkspaceSearchCatalogEntry(file: $0, root: root) }
        let patchedPathSearchIndex = previousPathSearchIndex?.applyingPatch(
            identity: WorkspaceSearchRootPathIndexIdentity(
                rootID: key.rootID,
                lifetimeID: key.lifetimeID,
                topologyGeneration: key.topologyGeneration
            ),
            entries: patchedEntries,
            changedFileIDs: builderOutput.pathIndexChangedFileIDs,
            policy: pathIndexPolicy
        )
        return RootCatalogShard(
            key: key,
            root: root,
            files: builderOutput.files,
            precomputedProjectionFiles: builderOutput.files.compactMap { file in
                let fileExtension = (file.name as NSString).pathExtension
                guard SyntaxManager.supportsCodeMap(fileExtension: fileExtension),
                      let language = SyntaxManager.shared.language(forFileExtension: fileExtension)
                else { return nil }
                return RootCatalogProjectionFile(file: file, language: language)
            },
            folders: builderOutput.folders,
            entries: patchedEntries,
            pathSearchIndex: patchedPathSearchIndex,
            appliedIndexGeneration: appliedIndexGeneration
        )
    }

    func rebuildRootCatalogShardAuthoritatively(
        root: WorkspaceRootRecord,
        key: RootCatalogShardKey,
        appliedIndexGeneration: UInt64,
        requirement: WorkspaceSearchCatalogAccessRequirement = .recordsAndPathIndexes
    ) {
        guard canPublishAnotherRootCatalogShard(rootID: root.id) else {
            #if DEBUG
                recordRootCatalogShardFallback(
                    rootID: root.id,
                    lifetimeID: key.lifetimeID,
                    reason: .retentionBoundary
                )
            #endif
            markRootCatalogShardDirty(
                rootID: root.id,
                lifetimeID: key.lifetimeID,
                lastAppliedIndexGeneration: appliedIndexGeneration,
                capability: requirement
            )
            publishedRootCatalogShardsByRootID.removeValue(forKey: root.id)
            return
        }
        let rebuiltShard = buildAuthoritativeRootCatalogShard(
            root: root,
            key: key,
            appliedIndexGeneration: appliedIndexGeneration,
            requirement: requirement
        )
        var publication = publishedRootCatalogShardsByRootID
        publication[root.id] = rebuiltShard
        publishedRootCatalogShardsByRootID = publication
        rootCatalogShardDeltaStatesByRootID[root.id] = RootCatalogShardDeltaState(
            lifetimeID: key.lifetimeID,
            lastAppliedIndexGeneration: appliedIndexGeneration,
            isDirty: false,
            capability: requirement
        )
        registerPublishedRootCatalogShard(rebuiltShard, kind: .authoritative)
    }

    func markRootCatalogShardDirty(
        rootID: UUID,
        lifetimeID: UUID,
        lastAppliedIndexGeneration: UInt64,
        capability: WorkspaceSearchCatalogAccessRequirement
    ) {
        rootCatalogShardDeltaStatesByRootID[rootID] = RootCatalogShardDeltaState(
            lifetimeID: lifetimeID,
            lastAppliedIndexGeneration: lastAppliedIndexGeneration,
            isDirty: true,
            capability: capability
        )
    }

    #if DEBUG
        func resetRootCatalogShardFallbackDiagnosticsIfLifetimeChanged(
            rootID: UUID,
            lifetimeID: UUID
        ) {
            guard rootCatalogShardFallbackLifetimeIDsByRootID[rootID] != lifetimeID else { return }
            rootCatalogShardFallbackLifetimeIDsByRootID[rootID] = lifetimeID
            rootCatalogShardFallbackCountsByRootID.removeValue(forKey: rootID)
            rootCatalogShardFallbackReasonCountsByRootID.removeValue(forKey: rootID)
        }

        func recordRootCatalogShardFallback(
            rootID: UUID,
            lifetimeID: UUID,
            reason: RootCatalogShardFallbackReason
        ) {
            resetRootCatalogShardFallbackDiagnosticsIfLifetimeChanged(
                rootID: rootID,
                lifetimeID: lifetimeID
            )
            rootCatalogShardFallbackCountsByRootID[rootID, default: 0] += 1
            rootCatalogShardFallbackReasonCountsByRootID[rootID, default: [:]][reason, default: 0] += 1
            assert(
                rootCatalogShardFallbackCountsByRootID[rootID]
                    == rootCatalogShardFallbackReasonCountsByRootID[rootID]?.values.reduce(0, +)
            )
        }
    #endif

    func buildRootCatalogShardPatch(
        event: WorkspaceAppliedIndexBatchEvent,
        previousShard: RootCatalogShard
    ) -> RootCatalogShardBuilderOutput? {
        guard let state = rootStatesByID[event.rootID] else { return nil }
        return Self.mergeRootCatalogShardRecords(
            event: event,
            root: state.root,
            previousRoot: previousShard.root,
            oldFiles: previousShard.files,
            oldFolders: previousShard.folders,
            filesByID: filesByID,
            foldersByID: foldersByID,
            fileIDsByPath: state.fileIDsByRelativePath,
            folderIDsByPath: state.folderIDsByRelativePath,
            managedOnlyFileIDs: managedOnlyFileIDs,
            managedOnlyFolderIDs: managedOnlyFolderIDs
        )
    }

    /// Merges immutable sorted records; publication, leases and admission remain with the caller.
    static func mergeRootCatalogShardRecords(
        event: WorkspaceAppliedIndexBatchEvent,
        root: WorkspaceRootRecord,
        previousRoot: WorkspaceRootRecord,
        oldFiles: [WorkspaceFileRecord],
        oldFolders: [WorkspaceFolderRecord],
        filesByID: [UUID: WorkspaceFileRecord],
        foldersByID: [UUID: WorkspaceFolderRecord],
        fileIDsByPath: [String: UUID],
        folderIDsByPath: [String: UUID],
        managedOnlyFileIDs: Set<UUID>,
        managedOnlyFolderIDs: Set<UUID>
    ) -> RootCatalogShardBuilderOutput? {
        guard root.id == event.rootID, previousRoot.id == root.id,
              root.name.utf8.elementsEqual(previousRoot.name.utf8),
              root.standardizedFullPath.utf8.elementsEqual(previousRoot.standardizedFullPath.utf8)
        else { return nil }
        let removedFileIDs = Set(event.removedFileIDs)
        let removedFolderIDs = Set(event.removedFolderIDs)
        let modifiedFileIDs = Set(event.modifiedFileIDs)
        let modifiedFolderIDs = Set(event.modifiedFolderIDs)
        let removedFilePaths = Set(event.removedFilePaths.map(StandardizedPath.relative))
        let removedFolderPaths = Set(event.removedFolderPaths.map(StandardizedPath.relative))
        guard removedFileIDs.count == event.removedFileIDs.count,
              removedFolderIDs.count == event.removedFolderIDs.count,
              modifiedFileIDs.count == event.modifiedFileIDs.count,
              modifiedFolderIDs.count == event.modifiedFolderIDs.count,
              removedFileIDs.isDisjoint(with: modifiedFileIDs),
              removedFolderIDs.isDisjoint(with: modifiedFolderIDs),
              !removedFolderIDs.contains(root.id), !removedFolderPaths.contains("")
        else { return nil }

        var fileReplacements: [UUID: WorkspaceFileRecord] = [:]
        for file in event.upsertedFiles {
            guard file.rootID == root.id, let authoritative = filesByID[file.id],
                  !managedOnlyFileIDs.contains(file.id),
                  fileIDsByPath[file.standardizedRelativePath] == file.id,
                  catalogFileBytesEqual(file, authoritative),
                  fileReplacements[file.id].map({ catalogFileBytesEqual($0, file) }) ?? true
            else { return nil }
            fileReplacements[file.id] = file
        }
        for id in modifiedFileIDs {
            guard let file = filesByID[id], file.rootID == root.id,
                  !managedOnlyFileIDs.contains(id), fileIDsByPath[file.standardizedRelativePath] == id,
                  fileReplacements[id].map({ catalogFileBytesEqual($0, file) }) ?? true
            else { return nil }
            fileReplacements[id] = file
        }
        var folderReplacements: [UUID: WorkspaceFolderRecord] = [:]
        for folder in event.upsertedFolders {
            guard folder.rootID == root.id, let authoritative = foldersByID[folder.id],
                  !managedOnlyFolderIDs.contains(folder.id),
                  folderIDsByPath[folder.standardizedRelativePath] == folder.id,
                  catalogFolderBytesEqual(folder, authoritative),
                  folderReplacements[folder.id].map({ catalogFolderBytesEqual($0, folder) }) ?? true
            else { return nil }
            folderReplacements[folder.id] = folder
        }
        for id in modifiedFolderIDs {
            guard let folder = foldersByID[id], folder.rootID == root.id,
                  !managedOnlyFolderIDs.contains(id), folderIDsByPath[folder.standardizedRelativePath] == id,
                  folderReplacements[id].map({ catalogFolderBytesEqual($0, folder) }) ?? true
            else { return nil }
            folderReplacements[id] = folder
        }
        let replacementFilePaths = Set(fileReplacements.values.map(\.standardizedRelativePath))
        let replacementFolderPaths = Set(folderReplacements.values.map(\.standardizedRelativePath))
        guard replacementFilePaths.count == fileReplacements.count,
              replacementFolderPaths.count == folderReplacements.count,
              removedFileIDs.isDisjoint(with: fileReplacements.keys),
              removedFolderIDs.isDisjoint(with: folderReplacements.keys),
              removedFilePaths.isDisjoint(with: replacementFilePaths),
              removedFolderPaths.isDisjoint(with: replacementFolderPaths)
        else { return nil }

        #if DEBUG
            var work = RootCatalogPatchWork()
            func filePrecedes(_ lhs: WorkspaceFileRecord, _ rhs: WorkspaceFileRecord) -> Bool {
                work.fileComparisons += 1
                return searchRootCatalogFilePrecedes(lhs, rhs)
            }
            func folderPrecedes(_ lhs: WorkspaceFolderRecord, _ rhs: WorkspaceFolderRecord) -> Bool {
                work.folderComparisons += 1
                return searchCatalogFolderPrecedes(lhs, rhs)
            }
        #else
            let filePrecedes = searchRootCatalogFilePrecedes
            let folderPrecedes = searchCatalogFolderPrecedes
        #endif

        // Only affected ancestor membership is collected, not another whole-root identity map.
        var neededFolderIDs = Set<UUID>()
        func validateParentChain(from startingID: UUID?) -> Bool {
            guard let startingID else { return false }
            var currentID = startingID
            var visited = Set<UUID>()
            while visited.insert(currentID).inserted {
                guard let folder = foldersByID[currentID], folder.rootID == root.id,
                      !managedOnlyFolderIDs.contains(currentID),
                      folderIDsByPath[folder.standardizedRelativePath] == currentID,
                      !removedFolderIDs.contains(currentID),
                      !removedFolderPaths.contains(folder.standardizedRelativePath)
                else { return false }
                neededFolderIDs.insert(currentID)
                if currentID == root.id {
                    return folder.standardizedRelativePath.isEmpty && folder.parentFolderID == nil
                }
                guard let parent = folder.parentFolderID else { return false }
                currentID = parent
            }
            return false
        }
        for folder in folderReplacements.values {
            guard validateParentChain(from: folder.id) else { return nil }
        }
        for file in fileReplacements.values {
            guard validateParentChain(from: file.parentFolderID) else { return nil }
        }

        var touchedFolderIDs = Set(folderReplacements.keys).union(removedFolderIDs)
        var absentFolderIDs = Set<UUID>()
        var representedNeededFolderIDs = Set(folderReplacements.keys).intersection(neededFolderIDs)
        var foundRemovedFolderIDs = Set<UUID>()
        var foundRemovedFolderPaths = Set<String>()
        var foundModifiedFolderIDs = Set<UUID>()
        // Resolve displaced identities before checking retained parent links in the merge pass.
        for folder in oldFolders {
            #if DEBUG
                work.folderVisits += 1
            #endif
            if modifiedFolderIDs.contains(folder.id) { foundModifiedFolderIDs.insert(folder.id) }
            if removedFolderIDs.contains(folder.id) { foundRemovedFolderIDs.insert(folder.id) }
            if removedFolderPaths.contains(folder.standardizedRelativePath) {
                foundRemovedFolderPaths.insert(folder.standardizedRelativePath)
            }
            if let replacement = folderReplacements[folder.id], folder.isByteIdentical(to: replacement) {
                folderReplacements.removeValue(forKey: folder.id)
                touchedFolderIDs.remove(folder.id)
                if neededFolderIDs.contains(folder.id) { representedNeededFolderIDs.insert(folder.id) }
                continue
            }
            let replacement = folderReplacements[folder.id]
            let removed = removedFolderIDs.contains(folder.id)
                || removedFolderPaths.contains(folder.standardizedRelativePath)
                || replacementFolderPaths.contains(folder.standardizedRelativePath)
            if let replacement {
                guard folder.parentFolderID == replacement.parentFolderID,
                      folder.standardizedRelativePath.utf8.elementsEqual(replacement.standardizedRelativePath.utf8),
                      folder.standardizedFullPath.utf8.elementsEqual(replacement.standardizedFullPath.utf8)
                else { return nil }
            } else if removed {
                guard foldersByID[folder.id].map({ $0.rootID != root.id || managedOnlyFolderIDs.contains($0.id) }) ?? true
                else { return nil }
                absentFolderIDs.insert(folder.id)
            }
            if removed || replacement != nil { touchedFolderIDs.insert(folder.id) }
            if neededFolderIDs.contains(folder.id), !absentFolderIDs.contains(folder.id) {
                representedNeededFolderIDs.insert(folder.id)
            }
        }
        guard foundRemovedFolderIDs == removedFolderIDs,
              foundRemovedFolderPaths == removedFolderPaths,
              foundModifiedFolderIDs == modifiedFolderIDs,
              neededFolderIDs.isSubset(of: representedNeededFolderIDs)
        else { return nil }
        #if DEBUG
            work.sortedFolderCount = folderReplacements.count
            work.sortedFileCount = fileReplacements.count
        #endif
        let folders: [WorkspaceFolderRecord]
        if folderReplacements.isEmpty, touchedFolderIDs.isEmpty, absentFolderIDs.isEmpty {
            folders = oldFolders
        } else {
            let sortedFolderReplacements = folderReplacements.values.sorted(by: folderPrecedes)
            var mergedFolders: [WorkspaceFolderRecord] = []
            mergedFolders.reserveCapacity(oldFolders.count + sortedFolderReplacements.count)
            var folderCursor = 0
            for folder in oldFolders {
                #if DEBUG
                    work.folderVisits += 1
                #endif
                if touchedFolderIDs.contains(folder.id) { continue }
                guard folder.parentFolderID.map({ !absentFolderIDs.contains($0) }) ?? true else { return nil }
                while folderCursor < sortedFolderReplacements.count,
                      folderPrecedes(sortedFolderReplacements[folderCursor], folder)
                {
                    mergedFolders.append(sortedFolderReplacements[folderCursor])
                    folderCursor += 1
                }
                mergedFolders.append(folder)
            }
            mergedFolders.append(contentsOf: sortedFolderReplacements[folderCursor...])
            folders = mergedFolders
        }

        let files: [WorkspaceFileRecord]
        var touchedFileIDs = Set(fileReplacements.keys).union(removedFileIDs)
        if fileReplacements.isEmpty, removedFileIDs.isEmpty, removedFilePaths.isEmpty,
           modifiedFileIDs.isEmpty, absentFolderIDs.isEmpty
        {
            files = oldFiles
        } else {
            let sortedFileReplacements = fileReplacements.values.sorted(by: filePrecedes)
            var mergedFiles: [WorkspaceFileRecord]?
            var fileCursor = 0
            var foundRemovedFileIDs = Set<UUID>()
            var foundRemovedFilePaths = Set<String>()
            var foundModifiedFileIDs = Set<UUID>()

            /// Until a real change, the retained prefix is byte-identical to the old array.
            func startFileMerge(before index: Int) {
                guard mergedFiles == nil else { return }
                mergedFiles = []
                mergedFiles?.reserveCapacity(oldFiles.count + sortedFileReplacements.count)
                mergedFiles?.append(contentsOf: oldFiles[..<index])
                #if DEBUG
                    work.fileBufferMaterializations += 1
                #endif
            }

            func appendFileReplacements(preceding file: WorkspaceFileRecord, at index: Int) {
                while fileCursor < sortedFileReplacements.count,
                      filePrecedes(sortedFileReplacements[fileCursor], file)
                {
                    startFileMerge(before: index)
                    mergedFiles?.append(sortedFileReplacements[fileCursor])
                    fileCursor += 1
                }
            }

            for (index, file) in oldFiles.enumerated() {
                #if DEBUG
                    work.fileVisits += 1
                #endif
                if modifiedFileIDs.contains(file.id) { foundModifiedFileIDs.insert(file.id) }
                if removedFileIDs.contains(file.id) { foundRemovedFileIDs.insert(file.id) }
                if removedFilePaths.contains(file.standardizedRelativePath) {
                    foundRemovedFilePaths.insert(file.standardizedRelativePath)
                }
                if let replacement = fileReplacements[file.id], file.isByteIdentical(to: replacement) {
                    touchedFileIDs.remove(file.id)
                    appendFileReplacements(preceding: file, at: index)
                    // Keep the original record and consume its byte-identical replacement.
                    guard fileCursor < sortedFileReplacements.count,
                          sortedFileReplacements[fileCursor].id == file.id
                    else { return nil }
                    fileCursor += 1
                    mergedFiles?.append(file)
                    continue
                }
                let replaced = fileReplacements[file.id] != nil
                let removed = removedFileIDs.contains(file.id)
                    || removedFilePaths.contains(file.standardizedRelativePath)
                    || replacementFilePaths.contains(file.standardizedRelativePath)
                if replaced || removed {
                    if !replaced {
                        guard filesByID[file.id].map({ $0.rootID != root.id || managedOnlyFileIDs.contains($0.id) }) ?? true
                        else { return nil }
                    }
                    startFileMerge(before: index)
                    touchedFileIDs.insert(file.id)
                    continue
                }
                guard file.parentFolderID.map({ !absentFolderIDs.contains($0) }) ?? true else { return nil }
                appendFileReplacements(preceding: file, at: index)
                mergedFiles?.append(file)
            }
            guard foundRemovedFileIDs == removedFileIDs,
                  foundRemovedFilePaths == removedFilePaths,
                  foundModifiedFileIDs == modifiedFileIDs
            else { return nil }
            if fileCursor < sortedFileReplacements.count {
                startFileMerge(before: oldFiles.count)
                mergedFiles?.append(contentsOf: sortedFileReplacements[fileCursor...])
            }
            files = mergedFiles ?? oldFiles
        }
        var output = RootCatalogShardBuilderOutput(
            files: files,
            folders: folders,
            logicalMutationCount: touchedFileIDs.count + touchedFolderIDs.count,
            pathIndexChangedFileIDs: touchedFileIDs
        )
        #if DEBUG
            output.work = work
        #endif
        return output
    }

    static func catalogFileBytesEqual(_ lhs: WorkspaceFileRecord, _ rhs: WorkspaceFileRecord) -> Bool {
        lhs.id == rhs.id && lhs.rootID == rhs.rootID && lhs.parentFolderID == rhs.parentFolderID
            && lhs.modificationDate.map(\.timeIntervalSinceReferenceDate.bitPattern)
            == rhs.modificationDate.map(\.timeIntervalSinceReferenceDate.bitPattern)
            && lhs.name.utf8.elementsEqual(rhs.name.utf8)
            && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
            && lhs.standardizedRelativePath.utf8.elementsEqual(rhs.standardizedRelativePath.utf8)
            && lhs.fullPath.utf8.elementsEqual(rhs.fullPath.utf8)
            && lhs.standardizedFullPath.utf8.elementsEqual(rhs.standardizedFullPath.utf8)
    }

    static func catalogFolderBytesEqual(_ lhs: WorkspaceFolderRecord, _ rhs: WorkspaceFolderRecord) -> Bool {
        lhs.id == rhs.id && lhs.rootID == rhs.rootID && lhs.parentFolderID == rhs.parentFolderID
            && lhs.modificationDate.map(\.timeIntervalSinceReferenceDate.bitPattern)
            == rhs.modificationDate.map(\.timeIntervalSinceReferenceDate.bitPattern)
            && lhs.name.utf8.elementsEqual(rhs.name.utf8)
            && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
            && lhs.standardizedRelativePath.utf8.elementsEqual(rhs.standardizedRelativePath.utf8)
            && lhs.fullPath.utf8.elementsEqual(rhs.fullPath.utf8)
            && lhs.standardizedFullPath.utf8.elementsEqual(rhs.standardizedFullPath.utf8)
    }
}
