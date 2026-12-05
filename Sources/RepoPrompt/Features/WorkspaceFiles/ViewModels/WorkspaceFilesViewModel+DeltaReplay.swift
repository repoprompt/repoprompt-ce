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
    // MARK: – Delta replay (public entry point)

    @MainActor
    func applyFileSystemDeltas(
        _ deltas: [FileSystemDelta],
        forRootKey rootKey: RootKey,
        deferIfUnfocused: Bool = true
    ) async {
        guard !deltas.isEmpty else { return }
        if deferIfUnfocused {
            await syncDeferredReplayRoutingState()
            let ingress = await workspaceFileContextStore.ingestDeferredReplayLiveDeltas(
                deltas,
                forRootKey: rootKey
            )
            await handleDeferredReplayIngressResult(ingress)
            return
        }
        let chunkSize: Int
        #if DEBUG
            chunkSize = max(deltaReplayChunkSizeOverride ?? max(deltas.count, 1), 1)
        #else
            chunkSize = max(deltas.count, 1)
        #endif
        let preparedBatch = await deltaReplayPreparationActor.prepare(
            rootKey: rootKey,
            deltas: deltas,
            chunkSize: chunkSize
        )
        await applyPreparedReplayBatch(preparedBatch, passIndex: 0)
    }

    @MainActor
    @discardableResult
    private func applyPreparedReplayBatch(
        _ preparedBatch: PreparedFileSystemReplayBatch,
        passIndex: Int,
        expectedRootGeneration: UInt64? = nil,
        expectedRoutingVersion: UInt64? = nil
    ) async -> Bool {
        guard !preparedBatch.chunks.isEmpty else { return true }
        #if DEBUG
            let totalStartMS = debugPerfTimestampMS()
            var replayedChunks: [RootReplayPerfSample] = []
        #endif
        var accumulator = ReplayRootPassAccumulator(rootKey: preparedBatch.rootKey)
        let chunkCount = preparedBatch.chunks.count
        for (chunkIndex, chunk) in preparedBatch.chunks.enumerated() {
            if let expectedRootGeneration,
               currentRootReplayIngressGeneration(forRootKey: preparedBatch.rootKey) != expectedRootGeneration
            {
                return false
            }
            if let expectedRoutingVersion,
               expectedRoutingVersion != deferredReplayRoutingVersion || !isWindowFocused
            {
                return false
            }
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
                var yieldedAfterChunk = false
                var yieldDurationMS = 0.0
            #endif
            if chunkIndex < chunkCount - 1 {
                #if DEBUG
                    let yieldStartMS = debugPerfTimestampMS()
                #endif
                await Task.yield()
                #if DEBUG
                    yieldedAfterChunk = true
                    yieldDurationMS = debugPerfElapsedMS(since: yieldStartMS)
                #endif
            }
            #if DEBUG
                if var sample = currentRootReplayPerfSample {
                    sample.passIndex = passIndex
                    sample.chunkIndexInPass = chunkIndex
                    sample.chunkCountInPass = chunkCount
                    sample.applyAwaitDurationMS = applyAwaitDurationMS
                    sample.yieldedAfterChunk = yieldedAfterChunk
                    sample.yieldDurationMSAfterChunk = yieldDurationMS
                    replayedChunks.append(sample)
                    currentRootReplayPerfSample = nil
                }
            #endif
        }
        #if DEBUG
            let rootPass = finalizeReplayRootPass(
                accumulator,
                passIndex: passIndex,
                chunkCount: chunkCount
            )
            lastImmediateReplayPerfSample = ImmediateReplayPerfSample(
                rootKey: preparedBatch.rootKey,
                passIndex: passIndex,
                chunkCount: chunkCount,
                totalDeltaCount: preparedBatch.preparedDeltas.count,
                queuedDeltaCount: preparedBatch.queuedDeltaCount,
                coalescedDeltaCount: preparedBatch.coalescedDeltaCount,
                discardedDeltaCount: preparedBatch.discardedDeltaCount,
                replayedChunks: replayedChunks,
                rootPass: rootPass,
                totalDurationMS: debugPerfElapsedMS(since: totalStartMS)
            )
        #else
            _ = finalizeReplayRootPass(
                accumulator,
                passIndex: passIndex,
                chunkCount: chunkCount
            )
        #endif
        return true
    }

    @MainActor
    @discardableResult
    func advanceDeferredReplayRoutingVersion() -> UInt64 {
        deferredReplayRoutingVersion &+= 1
        return deferredReplayRoutingVersion
    }

    @MainActor
    @discardableResult
    func advanceRootReplayIngressGeneration(forRootKey rootKey: RootKey) -> UInt64 {
        rootReplayIngressGenerationByRoot[rootKey, default: 0] &+= 1
        return rootReplayIngressGenerationByRoot[rootKey] ?? 0
    }

    @MainActor
    func currentRootReplayIngressGeneration(forRootKey rootKey: RootKey) -> UInt64? {
        rootReplayIngressGenerationByRoot[rootKey]
    }

    @MainActor
    func syncDeferredReplayRoutingState() async {
        await workspaceFileContextStore.updateDeferredReplayRoutingState(
            isWindowFocused: isWindowFocused,
            isReplayActive: isReplayingDeltas,
            routingVersion: deferredReplayRoutingVersion
        )
        #if DEBUG
            await workspaceFileContextStore.updateDeferredReplayImmediateChunkSizeOverride(deltaReplayChunkSizeOverride)
        #endif
    }

    @MainActor
    func handleDeferredReplayIngressResult(
        _ result: DeferredReplayIngressResult
    ) async {
        switch result {
        case let .preparedImmediate(immediate):
            guard currentRootReplayIngressGeneration(forRootKey: immediate.rootKey) == immediate.rootGeneration else {
                await workspaceFileContextStore.finishDeferredReplayPreparedImmediateIngress(immediate)
                return
            }
            guard immediate.routingVersion == deferredReplayRoutingVersion,
                  isWindowFocused,
                  !isReplayingDeltas
            else {
                await workspaceFileContextStore.finishDeferredReplayPreparedImmediateIngress(immediate)
                switch await workspaceFileContextStore.enqueueDeferredReplayDeltas(
                    immediate.sourceDeltas,
                    forRootKey: immediate.rootKey
                ) {
                case .queued, .droppedWhileOverflowed, .droppedStaleGeneration:
                    return
                case let .overflowRequiresRefresh(overflowedRootKey):
                    handleDeferredReplayOverflow(forRootKey: overflowedRootKey)
                case .preparedImmediate:
                    assertionFailure("enqueueDeferredDeltas should not produce prepared immediate work")
                }
                return
            }
            isReplayingDeltas = true
            _ = advanceDeferredReplayRoutingVersion()
            await syncDeferredReplayRoutingState()
            let activeRoutingVersion = deferredReplayRoutingVersion
            let completed = await applyPreparedReplayBatch(
                immediate.preparedBatch,
                passIndex: 0,
                expectedRootGeneration: immediate.rootGeneration,
                expectedRoutingVersion: activeRoutingVersion
            )
            isReplayingDeltas = false
            _ = advanceDeferredReplayRoutingVersion()
            await syncDeferredReplayRoutingState()
            await workspaceFileContextStore.finishDeferredReplayPreparedImmediateIngress(immediate)
            guard completed else {
                handleDeferredReplayOverflow(forRootKey: immediate.rootKey)
                return
            }
            if isWindowFocused,
               !isReplayingDeltas,
               await workspaceFileContextStore.hasDeferredReplayPendingWork()
            {
                await flushPendingDeltas()
            }
        case .queued, .droppedWhileOverflowed, .droppedStaleGeneration:
            return
        case let .overflowRequiresRefresh(overflowedRootKey):
            handleDeferredReplayOverflow(forRootKey: overflowedRootKey)
        }
    }

    @MainActor
    private func handleDeferredReplayOverflow(forRootKey rootKey: RootKey) {
        if Self.isLoggingEnabled {
            print("Δ-queue overflow for root \((rootKey as NSString).lastPathComponent); scheduling full refresh")
        }
        requestRefresh()
    }

    /// Pure delta-handler for already prepared deltas – **never** checks window focus.
    @MainActor
    func applyPreparedFileSystemDeltas(
        chunk: PreparedFileSystemReplayChunk,
        from batch: PreparedFileSystemReplayBatch,
        forRootKey rootKey: RootKey,
        accumulator: inout ReplayRootPassAccumulator
    ) async {
        let signpost = RepoFileReplayPerf.begin("applyReplayChunk")
        defer { RepoFileReplayPerf.end("applyReplayChunk", signpost) }
        #if DEBUG
            let totalStartMS = debugPerfTimestampMS()
        #endif
        guard let targetRootVM = rootFolders.first(where: { $0.standardizedFullPath == rootKey }) else { return }
        let workspaceRoot = workspaceFileContextRootsByRootKey[rootKey]

        let deltas = batch.preparedDeltas[chunk.range]
        var needsIndexRebuild = false
        var topologyChanged = false
        let shouldFlushPendingInserts = chunk.summary.fileAddedCount > 0
        var dirtyFolderStateStarts: [UUID: FolderViewModel] = [:]
        var requiresFullRootFolderStateRefresh = false
        var batchedSliceRebases: [String: ReplaySliceRebaseRequest] = [:]
        #if DEBUG
            let fileAddedCount = chunk.summary.fileAddedCount
            let fileRemovedCount = chunk.summary.fileRemovedCount
            let folderAddedCount = chunk.summary.folderAddedCount
            let folderRemovedCount = chunk.summary.folderRemovedCount
            let modifiedCount = chunk.summary.modifiedCount
            var folderModifiedCount = 0
            var folderModifiedCarriedDateCount = 0
            var folderModifiedFallbackStatSuccessCount = 0
            var folderModifiedSkippedNoDateCount = 0
            var removedSubtreeDescendantLookupCount = 0
            currentReplayParentLookupCount = 0
            var deltaLoopDurationMS = 0.0
            var pendingInsertRootCountBeforeFlush = 0
            var pendingInsertEntryCountBeforeFlush = 0
            var pendingInsertEntryCountForReplayedRootBeforeFlush = 0
            var pendingInsertEntryCountRemainingAfterFlush = 0
            var flushPendingInsertsDurationMS = 0.0
            var updateFolderStatesDurationMS = 0.0
            var usedFullRootFolderStateRefresh = false
            var dirtyFolderStateStartCount = 0
            var onRootFoldersChangedDurationMS = 0.0
            var usedIncrementalIndexCleanup = false
            var incrementalIndexCleanupDurationMS = 0.0
            var incrementalRemovedFolderCount = 0
            var incrementalRemovedFileCount = 0
            var incrementalIndexCleanupFallbackToRebuild = false
            var rebuildDurationMS: Double?
            var rebuildCleanupCandidateSelectionDurationMS: Double?
            var rebuildCleanupFolderRemovalDurationMS: Double?
            var rebuildCleanupFileRemovalDurationMS: Double?
            var rebuildTraversalDurationMS: Double?
            var rebuildCleanupCandidateFolderKeys: Int?
            var rebuildCleanupCandidateFileKeys: Int?
            var rebuildUsedOwnershipFallback: Bool?
            var sliceRebaseBatchInvocationCount = 0
            var sliceRebaseCandidateCount = 0
            var invalidateSnapshotDurationMS = 0.0
        #endif

        for transfer in chunk.renameTransfers {
            transferExpandedStateOnRename(
                oldAbs: transfer.oldAbsolutePath,
                newAbs: transfer.newAbsolutePath
            )
        }

        var removedSubtreesForCleanup: [RemovedFolderSubtree] = []
        var removedSubtreeRootPathsForCleanup = Set<String>()

        func flushRemovedSubtreesForCleanup() {
            guard !removedSubtreesForCleanup.isEmpty else { return }
            #if DEBUG
                let incrementalCleanupStartMS = debugPerfTimestampMS()
            #endif
            let cleanupOutcome = performBatchedIncrementalRemovedSubtreeCleanup(
                removedSubtreesForCleanup,
                rootKey: rootKey
            )
            removedSubtreesForCleanup.removeAll(keepingCapacity: true)
            removedSubtreeRootPathsForCleanup.removeAll(keepingCapacity: true)
            #if DEBUG
                usedIncrementalIndexCleanup = true
                incrementalIndexCleanupDurationMS += debugPerfElapsedMS(since: incrementalCleanupStartMS)
                incrementalRemovedFolderCount += cleanupOutcome.removedFolderCount
                incrementalRemovedFileCount += cleanupOutcome.removedFileCount
                removedSubtreeDescendantLookupCount += cleanupOutcome.descendantLookupCount
            #endif
            if !cleanupOutcome.succeeded {
                needsIndexRebuild = true
                #if DEBUG
                    incrementalIndexCleanupFallbackToRebuild = true
                #endif
            }
        }

        func flushRemovedSubtreesForCleanupIfNeeded(beforeAddingPath standardizedPath: String) {
            let matcher = RemovedFolderPathMatcher(removedFolderPaths: removedSubtreeRootPathsForCleanup)
            if matcher.containsPathEqualToOrInsideRemovedFolder(standardizedPath) {
                flushRemovedSubtreesForCleanup()
            }
        }

        func materializeStoreFolderAncestors(for relativePath: String) async {
            guard let rootID = workspaceRoot?.id else { return }
            let parentRel = StandardizedPath.relative((relativePath as NSString).deletingLastPathComponent)
            guard !parentRel.isEmpty else { return }

            var current = ""
            for component in parentRel.split(separator: "/") {
                current = current.isEmpty ? String(component) : "\(current)/\(component)"
                if let record = await workspaceFileContextStore.folder(rootID: rootID, relativePath: current) {
                    _ = handleNewFolder(record: record, onRootFolder: targetRootVM)
                }
            }
        }

        var processedDigests: [FileSystemDeltaDigest] = []
        processedDigests.reserveCapacity(chunk.deltaCount)
        var observedStoreDeltas: [PreparedFileSystemDelta] = []
        observedStoreDeltas.reserveCapacity(chunk.deltaCount)
        #if DEBUG
            let deltaLoopStartMS = debugPerfTimestampMS()
        #endif
        for prepared in deltas {
            let delta = prepared.delta
            let rel = prepared.relativePath
            let fullPath = prepared.absolutePath

            switch delta {
            case .fileAdded:
                flushRemovedSubtreesForCleanupIfNeeded(beforeAddingPath: fullPath)
                await materializeStoreFolderAncestors(for: rel)
                let replayPathMetadata = FileViewModel.PrecomputedPathMetadata.preparedReplay(
                    standardizedAbsolutePath: fullPath,
                    standardizedRelativePath: rel,
                    standardizedRootFolderPath: targetRootVM.standardizedFullPath
                )
                let fileRecordID: UUID?
                let parentFolderID: UUID?
                if let rootID = workspaceRoot?.id,
                   let record = await workspaceFileContextStore.file(rootID: rootID, relativePath: rel)
                {
                    fileRecordID = record.id
                    parentFolderID = record.parentFolderID
                } else {
                    fileRecordID = nil
                    parentFolderID = nil
                }
                if let outcome = await handleNewFile(
                    relativePath: rel,
                    onRootFolder: targetRootVM,
                    preparedReplayPathMetadata: replayPathMetadata,
                    recordID: fileRecordID,
                    parentFolderID: parentFolderID
                ) {
                    observedStoreDeltas.append(prepared)
                    if let parentFolder = outcome.parentFolderForStateRecompute {
                        dirtyFolderStateStarts[parentFolder.id] = parentFolder
                    } else {
                        requiresFullRootFolderStateRefresh = true
                    }
                } else {
                    requiresFullRootFolderStateRefresh = true
                }
                topologyChanged = true
                processedDigests.append(.fileAdded(rel))

            case .folderAdded:
                flushRemovedSubtreesForCleanupIfNeeded(beforeAddingPath: fullPath)
                await materializeStoreFolderAncestors(for: rel)
                let folderOutcome: FolderTopologyApplyOutcome? = if let rootID = workspaceRoot?.id,
                                                                    let record = await workspaceFileContextStore.folder(rootID: rootID, relativePath: rel)
                {
                    handleNewFolder(record: record, onRootFolder: targetRootVM)
                } else {
                    handleNewFolder(relativePath: rel, onRootFolder: targetRootVM)
                }
                if let outcome = folderOutcome {
                    observedStoreDeltas.append(prepared)
                    if let parentFolder = outcome.parentFolderForStateRecompute {
                        dirtyFolderStateStarts[parentFolder.id] = parentFolder
                    } else {
                        requiresFullRootFolderStateRefresh = true
                    }
                } else {
                    requiresFullRootFolderStateRefresh = true
                }
                topologyChanged = true
                processedDigests.append(.folderAdded(rel))

            case .fileRemoved:
                let fileVM = findFileByFullPath(fullPath)
                let formerParentFolder = fileVM?.parentFolder ?? parentFolderForRelativePath(rel, under: targetRootVM)
                if let fileVM {
                    removeFileFromParentChildrenArray(fileVM)
                    fileHierarchyIndex.removeFile(forKey: fullPath, expectedRootKey: rootKey)
                    observedStoreDeltas.append(prepared)
                    topologyChanged = true
                    if let formerParentFolder {
                        dirtyFolderStateStarts[formerParentFolder.id] = formerParentFolder
                    } else {
                        requiresFullRootFolderStateRefresh = true
                    }
                } else {
                    #if DEBUG
                        if Self.isLoggingEnabled {
                            print("Skipping removal for missing index entry: \(rel) under root \((rootKey as NSString).lastPathComponent)")
                        }
                    #endif
                }
                processedDigests.append(.fileRemoved(rel))

            case .folderRemoved:
                let removedSubtree: RemovedFolderSubtree? = if let folderVM = findFolderByFullPath(fullPath) {
                    removeFolderRecursive(in: targetRootVM, relativePath: folderVM.relativePath)
                } else {
                    removeFolderRecursive(in: targetRootVM, relativePath: rel)
                }
                if let removedSubtree {
                    observedStoreDeltas.append(prepared)
                    topologyChanged = true
                    if let formerParentFolder = removedSubtree.formerParentFolder ?? parentFolderForRelativePath(rel, under: targetRootVM) {
                        dirtyFolderStateStarts[formerParentFolder.id] = formerParentFolder
                    } else {
                        requiresFullRootFolderStateRefresh = true
                    }
                    removedSubtreesForCleanup.append(removedSubtree)
                    removedSubtreeRootPathsForCleanup.insert(removedSubtree.removedFolderFullPath)
                } else {
                    #if DEBUG
                        if Self.isLoggingEnabled {
                            print("Skipping folder removal for missing index entry: \(rel) under root \((rootKey as NSString).lastPathComponent)")
                        }
                    #endif
                }
                processedDigests.append(.folderRemoved(rel))

            case let .fileModified(_, maybeDate):
                if let fileVM = findFileByFullPath(fullPath) {
                    let sourceSnapshot = await trustworthySliceRebaseSourceSnapshot(for: fileVM)
                    observedStoreDeltas.append(prepared)
                    if let date = maybeDate {
                        await fileVM.setModificationDate(date, forceInvalidation: true)
                    } else {
                        do {
                            guard let workspaceRoot else {
                                throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(rootKey)'.")
                            }
                            let diskDate = try await workspaceFileContextStore.fileModificationDate(rootID: workspaceRoot.id, relativePath: rel)
                            await fileVM.setModificationDate(diskDate, forceInvalidation: true)
                        } catch {
                            await fileVM.setModificationDate(Date(), forceInvalidation: true)
                        }
                    }
                    let existingRebase = batchedSliceRebases[fileVM.standardizedFullPath]
                    batchedSliceRebases[fileVM.standardizedFullPath] = ReplaySliceRebaseRequest(
                        file: fileVM,
                        relativePath: rel,
                        sourceSnapshot: existingRebase?.sourceSnapshot ?? sourceSnapshot
                    )
                }
                processedDigests.append(.fileModified(rel))

            case let .folderModified(_, maybeDate):
                #if DEBUG
                    folderModifiedCount += 1
                    if maybeDate != nil {
                        folderModifiedCarriedDateCount += 1
                    }
                #endif
                if let folderVM = findFolderByFullPath(fullPath) {
                    observedStoreDeltas.append(prepared)
                    if let date = maybeDate {
                        folderVM.setModificationDate(date)
                    } else {
                        let diskDate: Date? = if let workspaceRoot {
                            try? await workspaceFileContextStore.itemModificationDateIfAvailable(rootID: workspaceRoot.id, relativePath: rel)
                        } else {
                            nil
                        }
                        if let diskDate {
                            #if DEBUG
                                folderModifiedFallbackStatSuccessCount += 1
                            #endif
                            folderVM.setModificationDate(diskDate)
                        } else {
                            #if DEBUG
                                folderModifiedSkippedNoDateCount += 1
                            #endif
                        }
                    }
                } else if maybeDate == nil {
                    #if DEBUG
                        folderModifiedSkippedNoDateCount += 1
                    #endif
                }
                processedDigests.append(.folderModified(rel))
            }
        }
        #if DEBUG
            deltaLoopDurationMS = debugPerfElapsedMS(since: deltaLoopStartMS)
        #endif

        flushRemovedSubtreesForCleanup()

        // Canonical store indexes are mutated by WorkspaceFileContextStore's watcher replay.
        // This path now only maintains the WorkspaceFiles UI projection.

        if shouldFlushPendingInserts {
            #if DEBUG
                let pendingInsertSnapshotBeforeFlush = pendingInsertPerfSnapshot(forRootKey: rootKey)
                pendingInsertRootCountBeforeFlush = pendingInsertSnapshotBeforeFlush.rootCount
                pendingInsertEntryCountBeforeFlush = pendingInsertSnapshotBeforeFlush.entryCount
                pendingInsertEntryCountForReplayedRootBeforeFlush = pendingInsertSnapshotBeforeFlush.entryCountForRoot
                let flushPendingInsertsStartMS = debugPerfTimestampMS()
            #endif
            flushPendingInserts()
            #if DEBUG
                flushPendingInsertsDurationMS = debugPerfElapsedMS(since: flushPendingInsertsStartMS)
                pendingInsertEntryCountRemainingAfterFlush = pendingInsertPerfSnapshot(forRootKey: rootKey).entryCount
            #endif
        }

        if topologyChanged {
            #if DEBUG
                let updateFolderStatesStartMS = debugPerfTimestampMS()
                dirtyFolderStateStartCount = dirtyFolderStateStarts.count
            #endif
            if requiresFullRootFolderStateRefresh {
                _ = updateFolderStateRecursive(targetRootVM)
                #if DEBUG
                    usedFullRootFolderStateRefresh = true
                #endif
            } else {
                recomputeAncestorStates(startingAtFolders: Array(dirtyFolderStateStarts.values))
            }
            #if DEBUG
                updateFolderStatesDurationMS = debugPerfElapsedMS(since: updateFolderStatesStartMS)
            #endif
        }

        if needsIndexRebuild {
            #if DEBUG
                let rebuildStartMS = debugPerfTimestampMS()
            #endif
            rebuildFileHierarchyIndex(for: targetRootVM)
            #if DEBUG
                rebuildDurationMS = debugPerfElapsedMS(since: rebuildStartMS)
                if let rebuildSample = lastIndexRebuildPerfSample, rebuildSample.rootKey == rootKey {
                    rebuildCleanupCandidateSelectionDurationMS = rebuildSample.cleanupCandidateSelectionDurationMS
                    rebuildCleanupFolderRemovalDurationMS = rebuildSample.cleanupFolderRemovalDurationMS
                    rebuildCleanupFileRemovalDurationMS = rebuildSample.cleanupFileRemovalDurationMS
                    rebuildTraversalDurationMS = rebuildSample.reindexTraversalDurationMS
                    rebuildCleanupCandidateFolderKeys = rebuildSample.cleanupCandidateFolderKeys
                    rebuildCleanupCandidateFileKeys = rebuildSample.cleanupCandidateFileKeys
                    rebuildUsedOwnershipFallback = rebuildSample.usedOwnershipFallback
                }
            #endif
        }

        accumulator.processedDigests.append(contentsOf: processedDigests)
        if topologyChanged {
            accumulator.topologyChanged = true
        }
        for (fullPath, request) in batchedSliceRebases {
            accumulator.sliceRebasesByFullPath[fullPath] = request
        }

        #if DEBUG
            currentRootReplayPerfSample = RootReplayPerfSample(
                rootKey: rootKey,
                coalesceDurationMS: batch.coalesceDurationMS,
                preparationDurationMS: batch.preparationDurationMS,
                batchQueuedDeltaCount: batch.queuedDeltaCount,
                batchCoalescedDeltaCount: batch.coalescedDeltaCount,
                batchDiscardedDeltaCount: batch.discardedDeltaCount,
                chunkDeltaCount: chunk.deltaCount,
                fileAddedCount: fileAddedCount,
                fileRemovedCount: fileRemovedCount,
                folderAddedCount: folderAddedCount,
                folderRemovedCount: folderRemovedCount,
                modifiedCount: modifiedCount,
                folderModifiedCount: folderModifiedCount,
                folderModifiedCarriedDateCount: folderModifiedCarriedDateCount,
                folderModifiedFallbackStatSuccessCount: folderModifiedFallbackStatSuccessCount,
                folderModifiedSkippedNoDateCount: folderModifiedSkippedNoDateCount,
                parentLookupCount: currentReplayParentLookupCount,
                removedSubtreeDescendantLookupCount: removedSubtreeDescendantLookupCount,
                deltaLoopDurationMS: deltaLoopDurationMS,
                pendingInsertRootCountBeforeFlush: pendingInsertRootCountBeforeFlush,
                pendingInsertEntryCountBeforeFlush: pendingInsertEntryCountBeforeFlush,
                pendingInsertEntryCountForReplayedRootBeforeFlush: pendingInsertEntryCountForReplayedRootBeforeFlush,
                pendingInsertEntryCountRemainingAfterFlush: pendingInsertEntryCountRemainingAfterFlush,
                flushPendingInsertsDurationMS: flushPendingInsertsDurationMS,
                updateFolderStatesDurationMS: updateFolderStatesDurationMS,
                usedFullRootFolderStateRefresh: usedFullRootFolderStateRefresh,
                dirtyFolderStateStartCount: dirtyFolderStateStartCount,
                onRootFoldersChangedDurationMS: onRootFoldersChangedDurationMS,
                usedIncrementalIndexCleanup: usedIncrementalIndexCleanup,
                incrementalIndexCleanupDurationMS: incrementalIndexCleanupDurationMS,
                incrementalRemovedFolderCount: incrementalRemovedFolderCount,
                incrementalRemovedFileCount: incrementalRemovedFileCount,
                incrementalIndexCleanupFallbackToRebuild: incrementalIndexCleanupFallbackToRebuild,
                rebuildDurationMS: rebuildDurationMS,
                rebuildCleanupCandidateSelectionDurationMS: rebuildCleanupCandidateSelectionDurationMS,
                rebuildCleanupFolderRemovalDurationMS: rebuildCleanupFolderRemovalDurationMS,
                rebuildCleanupFileRemovalDurationMS: rebuildCleanupFileRemovalDurationMS,
                rebuildTraversalDurationMS: rebuildTraversalDurationMS,
                rebuildCleanupCandidateFolderKeys: rebuildCleanupCandidateFolderKeys,
                rebuildCleanupCandidateFileKeys: rebuildCleanupCandidateFileKeys,
                rebuildUsedOwnershipFallback: rebuildUsedOwnershipFallback,
                sliceRebaseBatchInvocationCount: 0,
                sliceRebaseCandidateCount: 0,
                invalidateSnapshotDurationMS: invalidateSnapshotDurationMS,
                totalApplyDurationMS: debugPerfElapsedMS(since: totalStartMS)
            )
        #endif
    }

    @MainActor
    func finalizeReplayRootPass(
        _ accumulator: ReplayRootPassAccumulator,
        passIndex: Int,
        chunkCount: Int
    ) -> RootReplayPassPerfSample? {
        guard !accumulator.processedDigests.isEmpty else { return nil }
        let signpost = RepoFileReplayPerf.begin("finalizeReplayRootPass")
        defer { RepoFileReplayPerf.end("finalizeReplayRootPass", signpost) }
        #if DEBUG
            let finalizeStartMS = debugPerfTimestampMS()
            var onRootFoldersChangedDurationMS = 0.0
            var invalidateSnapshotDurationMS = 0.0
        #endif
        if accumulator.topologyChanged {
            #if DEBUG
                let invalidateSnapshotStartMS = debugPerfTimestampMS()
            #endif
            invalidateStaticSnapshot(forRootFullPath: accumulator.rootKey)
            #if DEBUG
                invalidateSnapshotDurationMS = debugPerfElapsedMS(since: invalidateSnapshotStartMS)
            #endif
        }
        #if DEBUG
            let onRootsChangedStartMS = debugPerfTimestampMS()
        #endif
        publishRootFoldersChanged()
        #if DEBUG
            onRootFoldersChangedDurationMS = debugPerfElapsedMS(since: onRootsChangedStartMS)
        #endif
        fileSystemDeltasAppliedPublisher.send(
            FileSystemDeltasAppliedEvent(rootKey: accumulator.rootKey, deltas: accumulator.processedDigests)
        )
        let sliceRebases = Array(accumulator.sliceRebasesByFullPath.values)
        scheduleSliceRebasesForModifiedFiles(sliceRebases)
        #if DEBUG
            return RootReplayPassPerfSample(
                rootKey: accumulator.rootKey,
                passIndex: passIndex,
                chunkCount: chunkCount,
                digestCount: accumulator.processedDigests.count,
                topologyChanged: accumulator.topologyChanged,
                onRootFoldersChangedInvocationCount: 1,
                snapshotInvalidationCount: accumulator.topologyChanged ? 1 : 0,
                deltaAppliedPublisherInvocationCount: 1,
                sliceRebaseBatchInvocationCount: sliceRebases.isEmpty ? 0 : 1,
                sliceRebaseCandidateCount: sliceRebases.count,
                onRootFoldersChangedDurationMS: onRootFoldersChangedDurationMS,
                invalidateSnapshotDurationMS: invalidateSnapshotDurationMS,
                finalizeDurationMS: debugPerfElapsedMS(since: finalizeStartMS)
            )
        #else
            return nil
        #endif
    }

    /// Update the cached expansion set when a folder is renamed (simple parent‐preserving rename).
    @MainActor
    private func transferExpandedStateOnRename(oldAbs: String, newAbs: String) {
        let oldStd = (oldAbs as NSString).standardizingPath
        let newStd = (newAbs as NSString).standardizingPath
        var toRemove: [String] = []
        var toAdd: [String] = []
        for path in expandedFolderPaths {
            if path == oldStd || path.hasPrefix(oldStd.hasSuffix("/") ? oldStd : oldStd + "/") {
                let suffix = String(path.dropFirst(oldStd.count))
                let mapped = newStd + suffix
                toRemove.append(path)
                toAdd.append((mapped as NSString).standardizingPath)
            }
        }
        for p in toRemove {
            expandedFolderPaths.remove(p)
        }
        for p in toAdd {
            expandedFolderPaths.insert(p)
        }
    }

    @MainActor
    private func applyCachedExpansionStateIfNeeded(to folder: FolderViewModel) {
        guard expandedFolderPaths.contains(folder.standardizedFullPath) else { return }
        let wasApplying = isApplyingExpansionState
        isApplyingExpansionState = true
        _ = expandParentChain(of: folder)
        isApplyingExpansionState = wasApplying
    }

    @MainActor
    func handleNewFolder(record: WorkspaceFolderRecord, onRootFolder root: FolderViewModel) -> FolderTopologyApplyOutcome? {
        handleNewFolder(
            relativePath: record.standardizedRelativePath,
            onRootFolder: root,
            recordID: record.id,
            modificationDate: record.modificationDate ?? Date()
        )
    }

    @MainActor
    func handleNewFolder(
        relativePath: String,
        onRootFolder root: FolderViewModel,
        recordID: UUID? = nil,
        modificationDate: Date = Date()
    ) -> FolderTopologyApplyOutcome? {
        let parentFolderForStateRecompute = parentFolderForRelativePath(relativePath, under: root)
        // Build the absolute path for this folder under the given root
        let absPath = (root.fullPath as NSString).appendingPathComponent(relativePath)
        let standardizedAbsPath = (absPath as NSString).standardizingPath

        // ──────────────────────────────────────────────────────────────────
        // A) Folder already in the index?
        // ──────────────────────────────────────────────────────────────────
        if let found = findFolderByFullPath(standardizedAbsPath) {
            if let recordID, found.id != recordID {
                adoptCanonicalFolderIDForStoreCorrelation(found, canonicalID: recordID)
            }

            // 1️⃣ Always refresh the timestamp
            found.setModificationDate(Date())

            // 2️⃣ If it is currently *detached* (parent == nil and not a root),
            //     make sure it is linked back into the visible hierarchy.
            let isRoot = rootFolders.contains { $0.id == found.id }
            let isLinked = (found.parent != nil) || isRoot
            if !isLinked {
                // Ensure the ancestor chain exists, then attach
                createMissingParentFolder(
                    parentPath: (relativePath as NSString)
                        .deletingLastPathComponent,
                    under: root
                )
                insertFolder(
                    found,
                    under: root,
                    relativePath: relativePath
                )
            }
            applyCachedExpansionStateIfNeeded(to: found)
            return FolderTopologyApplyOutcome(
                parentFolderForStateRecompute: found.parent ?? parentFolderForStateRecompute
            )
        }

        // ──────────────────────────────────────────────────────────────────
        // B) Brand new folder – create, index, attach
        // ──────────────────────────────────────────────────────────────────
        let folder = Folder(
            id: recordID ?? UUID(),
            name: (relativePath as NSString).lastPathComponent,
            path: standardizedAbsPath,
            modificationDate: modificationDate
        )
        // For _git_data subtree: use dateNewest sort override so newest items appear first
        let isGitDataRoot = root.isSystemRoot && root.name == "_git_data"
        let sortOverride: SortMethod? = isGitDataRoot ? .dateNewest : nil
        let folderVM = FolderViewModel(
            folder: folder,
            rootPath: root.fullPath,
            sortMethodOverride: sortOverride
        )

        // Index before attaching so later incremental file materialization can reuse the store-ID folder.
        fileHierarchyIndex.insertFolder(folderVM, rootKey: root.standardizedFullPath)
        // Attach (creating any missing ancestors)
        insertFolder(folderVM, under: root, relativePath: relativePath)
        applyCachedExpansionStateIfNeeded(to: folderVM)
        return FolderTopologyApplyOutcome(
            parentFolderForStateRecompute: folderVM.parent ?? parentFolderForStateRecompute
        )
    }

    func removeFolder(atRelativePath relativePath: String, from root: FolderViewModel) {
        _ = removeFolderRecursive(in: root, relativePath: relativePath)
    }

    /// Insert a FolderViewModel under the correct parent in the tree, creating
    /// intermediate parent folders if needed.
    @MainActor
    func insertFolder(
        _ folderVM: FolderViewModel,
        under root: FolderViewModel,
        relativePath: String
    ) {
        let comps = relativePath.split(separator: "/").map(String.init)
        guard comps.count > 1 else {
            guard canAttachFolder(folderVM, to: root) else {
                logInvalidFolderAttach(child: folderVM, parent: root, root: root, reason: "invalid-root-attachment")
                return
            }
            root.addChild(.folder(folderVM))
            registerExpansionTracking(for: folderVM)
            return
        }

        let parentRel = comps.dropLast().joined(separator: "/")
        let rootFull = root.standardizedFullPath
        let parentFull = (
            (rootFull as NSString)
                .appendingPathComponent(parentRel) as NSString
        )
        .standardizingPath

        if let parent = fileHierarchyIndex.foldersByFullPath[parentFull] {
            let isRoot = rootFolders.contains { $0.id == parent.id }
            let isLinked = (parent.parent != nil) || isRoot
            if !isLinked { createMissingParentFolder(parentPath: parentRel, under: root) }

            guard canAttachFolder(folderVM, to: parent) else {
                logInvalidFolderAttach(child: folderVM, parent: parent, root: root, reason: "invalid-parent-attachment")
                return
            }
            parent.addChild(.folder(folderVM))
            registerExpansionTracking(for: folderVM)
            return
        }

        // Parent chain missing → build once, *then* attach
        createMissingParentFolder(parentPath: parentRel, under: root)
        if let parent = fileHierarchyIndex.foldersByFullPath[parentFull] {
            guard canAttachFolder(folderVM, to: parent) else {
                logInvalidFolderAttach(child: folderVM, parent: parent, root: root, reason: "invalid-parent-attachment")
                return
            }
            parent.addChild(.folder(folderVM))
            registerExpansionTracking(for: folderVM)
        }
    }

    // ─────────────────────────────────────────────────────────────
    // MARK: - Insert batching helpers

    /// ─────────────────────────────────────────────────────────────
    @MainActor
    private func canAttachFolder(_ child: FolderViewModel, to parent: FolderViewModel) -> Bool {
        if child.id == parent.id { return false }
        let parentPath = parent.standardizedFullPath
        let childPath = child.standardizedFullPath
        if childPath == parentPath { return false }
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        return childPath.hasPrefix(prefix)
    }

    @MainActor
    private func logInvalidFolderAttach(
        child: FolderViewModel,
        parent: FolderViewModel,
        root: FolderViewModel,
        reason: String
    ) {
        guard Self.isLoggingEnabled else { return }
        print("Skipped folder attach (\(reason)): child=\(child.standardizedFullPath) parent=\(parent.standardizedFullPath) root=\(root.standardizedFullPath)")
    }

    @MainActor
    private func enqueueInsert(child: FileSystemItemType, into parent: FolderViewModel) {
        pendingChildInserts[parent.id, default: []].append(child)
        pendingInsertParents[parent.id] = parent

        guard !isInsertFlushScheduled else { return }
        isInsertFlushScheduled = true

        // Flush on the next turn (same tick/next tick), coalescing multiple inserts.
        Task { [weak self] in
            await Task.yield()
            await MainActor.run {
                self?.flushPendingInserts()
            }
        }
    }

    #if DEBUG
        @MainActor
        private func pendingInsertPerfSnapshot(forRootKey rootKey: RootKey) -> PendingInsertPerfSnapshot {
            let parentsByID = pendingInsertParents
            var rootKeys: Set<String> = []
            var totalEntryCount = 0
            var entryCountForRoot = 0
            for (parentID, children) in pendingChildInserts {
                totalEntryCount += children.count
                guard let parent = parentsByID[parentID] else { continue }
                let parentRootKey = StandardizedPath.absolute(parent.rootPath)
                rootKeys.insert(parentRootKey)
                if parentRootKey == rootKey {
                    entryCountForRoot += children.count
                }
            }
            return PendingInsertPerfSnapshot(
                rootCount: rootKeys.count,
                entryCount: totalEntryCount,
                entryCountForRoot: entryCountForRoot
            )
        }
    #endif

    @MainActor
    func flushPendingInserts() {
        // Always clear the schedule flag so new enqueues can schedule another flush.
        isInsertFlushScheduled = false

        guard !pendingChildInserts.isEmpty else {
            pendingInsertParents.removeAll(keepingCapacity: true)
            return
        }

        let pending = pendingChildInserts
        pendingChildInserts.removeAll(keepingCapacity: true)

        let largeBatchThreshold = 500
        for (parentID, children) in pending {
            guard let parent = pendingInsertParents[parentID], !children.isEmpty else { continue }

            // Defensive dedupe in case identical inserts land in the same tick.
            var seen = Set<UUID>()
            let uniqueChildren: [FileSystemItemType] = children.filter { item in
                switch item {
                case let .file(file):
                    seen.insert(file.id).inserted
                case let .folder(folder):
                    seen.insert(folder.id).inserted
                }
            }
            guard !uniqueChildren.isEmpty else { continue }

            // One parent mutation per tick, per parent.
            if uniqueChildren.count == 1, let onlyChild = uniqueChildren.first {
                parent.addChild(onlyChild)
            } else if uniqueChildren.count <= largeBatchThreshold {
                parent.addChildrenBatch(uniqueChildren, recomputeCheckbox: true)
            } else {
                parent.addChildrenBatch(
                    uniqueChildren,
                    options: .init(
                        recomputeCheckbox: false,
                        ensureSorted: false,
                        rebuildChildren: true
                    )
                )
                parent.sortChildrenIfNeeded(currentSortMethod, recomputeCheckbox: true, recursion: .depth(0))
            }
        }

        pendingInsertParents.removeAll(keepingCapacity: true)
    }

    /// Create the intermediate parent folder if it doesn’t exist,
    /// plus recursively ensure that folder is inserted in the tree.
    @MainActor
    func createMissingParentFolder(
        parentPath: String,
        under root: FolderViewModel
    ) {
        // 0️⃣ Nothing to create
        guard !parentPath.isEmpty else { return }

        let rootFull = root.standardizedFullPath
        let parentFull = (
            (rootFull as NSString)
                .appendingPathComponent(parentPath) as NSString
        )
        .standardizingPath

        // 1️⃣ Folder already in the index?
        if let existing = fileHierarchyIndex.foldersByFullPath[parentFull] {
            // ── If it is *not yet* inside the tree, attach it now ────────────
            let isRoot = rootFolders.contains { $0.id == existing.id }
            let isLinked = (existing.parent != nil) || isRoot

            if !isLinked {
                // Ensure its own parent chain exists first
                let grandRel = (parentPath as NSString).deletingLastPathComponent
                if !grandRel.isEmpty {
                    createMissingParentFolder(parentPath: grandRel, under: root)
                }
                // Finally hook it into the hierarchy
                insertFolder(existing, under: root, relativePath: parentPath)
            }
            return // ✅ done
        }

        // 2️⃣ Build and register a brand‑new FolderViewModel
        let folder = Folder(
            name: (parentPath as NSString).lastPathComponent,
            path: parentFull,
            modificationDate: Date()
        )
        // For _git_data subtree: use dateNewest sort override so newest items appear first
        let isGitDataRoot = root.isSystemRoot && root.name == "_git_data"
        let sortOverride: SortMethod? = isGitDataRoot ? .dateNewest : nil
        let parentVM = FolderViewModel(
            folder: folder,
            rootPath: root.fullPath,
            sortMethodOverride: sortOverride
        )
        fileHierarchyIndex.insertFolder(parentVM, rootKey: root.standardizedFullPath)

        // 3️⃣ Make sure *its* parent exists
        let grandRel = (parentPath as NSString).deletingLastPathComponent
        if !grandRel.isEmpty {
            createMissingParentFolder(parentPath: grandRel, under: root)
        }

        // 4️⃣ Attach to the tree
        insertFolder(parentVM, under: root, relativePath: parentPath)
    }

    // ============================================================
    // MARK: - File insertion

    /// ============================================================
    @MainActor
    func parentFolderForRelativePath(
        _ relativePath: String,
        under root: FolderViewModel
    ) -> FolderViewModel? {
        #if DEBUG
            currentReplayParentLookupCount += 1
        #endif
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let parentRelativePath = StandardizedPath.relative(
            (standardizedRelativePath as NSString).deletingLastPathComponent
        )
        guard !parentRelativePath.isEmpty else { return root }
        let parentFullPath = StandardizedPath.join(
            standardizedRoot: root.standardizedFullPath,
            standardizedRelativePath: parentRelativePath
        )
        return fileHierarchyIndex.foldersByFullPath[parentFullPath]
    }

    private func storeContentProvider(
        for root: FolderViewModel,
        relativePath: String,
        fallbackFullPath: String
    ) -> (any FileViewModelContentProvider)? {
        guard let workspaceRoot = workspaceFileContextRootsByRootKey[root.standardizedFullPath] else {
            return nil
        }
        return StoreFileViewModelContentProvider(
            store: workspaceFileContextStore,
            rootID: workspaceRoot.id,
            relativePath: relativePath,
            fallbackFullPath: fallbackFullPath
        )
    }

    @MainActor
    func handleNewFile(
        record: WorkspaceFileRecord,
        onRootFolder root: FolderViewModel,
        useRecordModificationDateForExistingFile: Bool = false
    ) async -> FileAdditionApplyOutcome? {
        let metadata = FileViewModel.PrecomputedPathMetadata.preparedReplay(
            standardizedAbsolutePath: record.standardizedFullPath,
            standardizedRelativePath: record.standardizedRelativePath,
            standardizedRootFolderPath: root.standardizedFullPath
        )
        return await handleNewFile(
            relativePath: record.standardizedRelativePath,
            onRootFolder: root,
            preparedReplayPathMetadata: metadata,
            recordID: record.id,
            parentFolderID: record.parentFolderID,
            modificationDate: record.modificationDate ?? Date(),
            useProvidedModificationDateForExistingFile: useRecordModificationDateForExistingFile,
            expectedRootID: record.rootID
        )
    }

    @MainActor
    private func materializeStoreFolderAncestors(
        for relativePath: String,
        onRootFolder root: FolderViewModel,
        rootID: UUID
    ) async {
        let parentRel = StandardizedPath.relative((relativePath as NSString).deletingLastPathComponent)
        guard !parentRel.isEmpty else { return }

        var current = ""
        for component in parentRel.split(separator: "/") {
            guard !Task.isCancelled else { return }
            current = current.isEmpty ? String(component) : "\(current)/\(component)"
            if let record = await workspaceFileContextStore.folder(rootID: rootID, relativePath: current) {
                let rootKey = StandardizedPath.absolute(root.standardizedFullPath)
                guard workspaceFileContextRootsByRootKey[rootKey]?.id == rootID,
                      rootFolders.contains(where: { $0.id == root.id })
                else {
                    return
                }
                _ = handleNewFolder(record: record, onRootFolder: root)
            }
        }
    }

    @MainActor
    func materializeFileViewModel(
        record: WorkspaceFileRecord
    ) async -> FileViewModel? {
        guard !Task.isCancelled else { return nil }
        guard let currentRecord = await workspaceFileContextStore.file(
            rootID: record.rootID,
            relativePath: record.standardizedRelativePath
        ) else {
            return nil
        }

        guard let rootRecord = workspaceFileContextRootsByRootKey.values.first(where: { $0.id == currentRecord.rootID }) else {
            return nil
        }
        let rootKey = rootKey(forPath: rootRecord.standardizedFullPath)
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == currentRecord.rootID else {
            return nil
        }
        guard let rootFolder = rootFolders.first(where: { $0.id == currentRecord.rootID || $0.standardizedFullPath == rootKey }) else {
            return nil
        }

        await materializeStoreFolderAncestors(
            for: currentRecord.standardizedRelativePath,
            onRootFolder: rootFolder,
            rootID: currentRecord.rootID
        )
        guard !Task.isCancelled,
              workspaceFileContextRootsByRootKey[rootKey]?.id == currentRecord.rootID,
              rootFolders.contains(where: { $0.id == rootFolder.id })
        else {
            return nil
        }

        guard let outcome = await handleNewFile(
            record: currentRecord,
            onRootFolder: rootFolder
        ) else {
            return nil
        }
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == currentRecord.rootID,
              rootFolders.contains(where: { $0.id == rootFolder.id })
        else {
            fileHierarchyIndex.removeFile(forKey: currentRecord.standardizedFullPath, expectedRootKey: rootKey)
            return nil
        }
        flushPendingInserts()
        if let parent = outcome.parentFolderForStateRecompute {
            recomputeAncestorStates(startingAt: parent)
        }
        invalidateStaticSnapshot(forRootFullPath: rootKey)
        await clearPathResolutionCaches()
        publishRootFoldersChanged()
        return outcome.file
    }

    @MainActor
    func handleNewFile(
        relativePath: String,
        onRootFolder root: FolderViewModel,
        preparedReplayPathMetadata: FileViewModel.PrecomputedPathMetadata? = nil,
        recordID: UUID? = nil,
        parentFolderID: UUID? = nil,
        modificationDate: Date = Date(),
        useProvidedModificationDateForExistingFile: Bool = false,
        expectedRootID: UUID? = nil
    ) async -> FileAdditionApplyOutcome? {
        guard isCurrentAttachedRoot(root, expectedRootID: expectedRootID) else { return nil }

        let stdAbs: String
        if let preparedReplayPathMetadata {
            stdAbs = preparedReplayPathMetadata.standardizedFullPath
        } else {
            let absPath = (root.standardizedFullPath as NSString).appendingPathComponent(relativePath)
            stdAbs = (absPath as NSString).standardizingPath
        }
        let creationKey = makeCreationKey(rootFullPath: root.standardizedFullPath, relPath: relativePath)
        let intendedParentFolder = parentFolderForRelativePath(relativePath, under: root)
        let parentRelativePath = StandardizedPath.relative((relativePath as NSString).deletingLastPathComponent)
        if let intendedParentFolder,
           let parentFolderID,
           intendedParentFolder.id != parentFolderID
        {
            adoptCanonicalFolderIDForStoreCorrelation(intendedParentFolder, canonicalID: parentFolderID)
        } else if !parentRelativePath.isEmpty,
                  let intendedParentFolder,
                  let workspaceRoot = workspaceFileContextRootsByRootKey[root.standardizedFullPath]
        {
            let parentRecord = await workspaceFileContextStore.folder(
                rootID: workspaceRoot.id,
                relativePath: parentRelativePath
            )
            guard isCurrentAttachedRoot(root, expectedRootID: expectedRootID) else { return nil }
            if let parentRecord, intendedParentFolder.id != parentRecord.id {
                adoptCanonicalFolderIDForStoreCorrelation(intendedParentFolder, canonicalID: parentRecord.id)
            }
        }

        // If already tracked, only refresh m-date & scan. If store replay later supplies
        // the canonical record ID, replace an optimistic UUID-backed VM so UI identity
        // stays correlated with WorkspaceFileRecord.id.
        if let existing = findFileByFullPath(stdAbs) {
            if let recordID, existing.id != recordID {
                removeFileFromParentChildrenArray(existing)
                fileHierarchyIndex.removeFile(forKey: stdAbs, expectedRootKey: root.standardizedFullPath)
            } else {
                let resolvedModificationDate: Date
                if useProvidedModificationDateForExistingFile {
                    resolvedModificationDate = modificationDate
                } else {
                    do {
                        guard let workspaceRoot = workspaceFileContextRootsByRootKey[root.standardizedFullPath] else {
                            throw FileManagerError.fileSystemServiceNotFoundWithContext("Workspace store root unavailable for '\(root.standardizedFullPath)'.")
                        }
                        resolvedModificationDate = try await workspaceFileContextStore.fileModificationDate(
                            rootID: workspaceRoot.id,
                            relativePath: relativePath
                        )
                    } catch {
                        resolvedModificationDate = Date()
                    }
                }
                guard isCurrentAttachedRoot(root, expectedRootID: expectedRootID) else { return nil }
                await existing.setModificationDate(resolvedModificationDate, forceInvalidation: true)
                guard isCurrentAttachedRoot(root, expectedRootID: expectedRootID) else { return nil }
                if newlyCreatedFilePaths.remove(creationKey) != nil {
                    performSelectionBatch { existing.setIsChecked(true) }
                }
                return FileAdditionApplyOutcome(
                    file: existing,
                    parentFolderForStateRecompute: existing.parentFolder ?? intendedParentFolder
                )
            }
        }

        guard isCurrentAttachedRoot(root, expectedRootID: expectedRootID) else { return nil }

        let newFile = File(
            id: recordID ?? UUID(),
            name: (relativePath as NSString).lastPathComponent,
            path: stdAbs,
            modificationDate: modificationDate
        )

        let fileVM = if let preparedReplayPathMetadata {
            FileViewModel(
                file: newFile,
                rootIdentifier: root.id,
                rootFolderPath: root.fullPath,
                fileSystemService: nil,
                precomputedPathMetadata: preparedReplayPathMetadata,
                contentProvider: storeContentProvider(
                    for: root,
                    relativePath: relativePath,
                    fallbackFullPath: stdAbs
                )
            )
        } else {
            FileViewModel(
                file: newFile,
                rootPath: root.fullPath,
                rootIdentifier: root.id,
                rootFolderPath: root.fullPath,
                fileSystemService: nil,
                contentProvider: storeContentProvider(
                    for: root,
                    relativePath: relativePath,
                    fallbackFullPath: stdAbs
                )
            )
        }

        attachSelectionCallback(to: fileVM) // ← lightweight

        fileHierarchyIndex.insertFile(fileVM, rootKey: root.standardizedFullPath)

        insertFile(fileVM, under: root, relativePath: relativePath)

        if newlyCreatedFilePaths.remove(creationKey) != nil {
            performSelectionBatch { fileVM.setIsChecked(true) }
        }

        return FileAdditionApplyOutcome(
            file: fileVM,
            parentFolderForStateRecompute: parentFolderForRelativePath(relativePath, under: root) ?? intendedParentFolder
        )
    }

    @MainActor
    func insertFile(
        _ fileVM: FileViewModel,
        under root: FolderViewModel,
        relativePath: String
    ) {
        let comps = relativePath.split(separator: "/").map(String.init)
        guard comps.count > 1 else {
            enqueueInsert(child: .file(fileVM), into: root)
            return
        }

        let parentRel = comps.dropLast().joined(separator: "/")
        let rootFull = root.standardizedFullPath
        let parentFull = (
            (rootFull as NSString)
                .appendingPathComponent(parentRel) as NSString
        )
        .standardizingPath

        if let parent = fileHierarchyIndex.foldersByFullPath[parentFull] {
            // ⚠️ If parent is detached, fix the chain first
            let isRoot = rootFolders.contains { $0.id == parent.id }
            let isLinked = (parent.parent != nil) || isRoot
            if !isLinked {
                createMissingParentFolder(parentPath: parentRel, under: root)
            }
            // Mutate the same instance we enqueue into (avoid "re-read then update old ref").
            let targetParent = fileHierarchyIndex.foldersByFullPath[parentFull] ?? parent
            enqueueInsert(child: .file(fileVM), into: targetParent)
            return // ✅ done
        }

        // Parent chain missing – create once, then enqueue under the now-materialized parent
        createMissingParentFolder(parentPath: parentRel, under: root)
        if let parent = fileHierarchyIndex.foldersByFullPath[parentFull] {
            enqueueInsert(child: .file(fileVM), into: parent)
        } else {
            // Defensive fallback; should be unreachable but avoids dropping inserts.
            enqueueInsert(child: .file(fileVM), into: root)
        }
    }

    @MainActor
    @discardableResult
    func removeFolderRecursive(in folder: FolderViewModel, relativePath: String) -> RemovedFolderSubtree? {
        var visitedFolderIDs = Set<UUID>()
        return removeFolderRecursive(in: folder, relativePath: relativePath, visitedFolderIDs: &visitedFolderIDs)
    }

    @MainActor
    @discardableResult
    func removeFolderRecursive(
        in folder: FolderViewModel,
        relativePath: String,
        visitedFolderIDs: inout Set<UUID>
    ) -> RemovedFolderSubtree? {
        guard visitedFolderIDs.insert(folder.id).inserted else { return nil }
        for child in folder.children {
            switch child {
            case let .folder(subFolder):
                if subFolder.relativePath == relativePath {
                    let removed = RemovedFolderSubtree(
                        removedFolder: subFolder,
                        formerParentFolder: folder,
                        removedFolderFullPath: subFolder.standardizedFullPath
                    )
                    unregisterExpansionTracking(for: subFolder)
                    folder.removeSubfolder(subFolder)
                    return removed
                }
                if let removed = removeFolderRecursive(in: subFolder, relativePath: relativePath, visitedFolderIDs: &visitedFolderIDs) {
                    return removed
                }
            case .file:
                continue
            }
        }
        return nil
    }

    @MainActor
    private func collectSubtreeSnapshot(from folder: FolderViewModel) -> (
        folderPaths: Set<String>,
        filePaths: Set<String>,
        fileViewModels: [FileViewModel]
    ) {
        var folderPaths: Set<String> = []
        var filePaths: Set<String> = []
        var fileViewModels: [FileViewModel] = []
        var visitedFolderIDs: Set<UUID> = []
        var stack: [FolderViewModel] = [folder]
        while let current = stack.popLast() {
            guard visitedFolderIDs.insert(current.id).inserted else { continue }
            folderPaths.insert(current.standardizedFullPath)
            for child in current.children {
                switch child {
                case let .folder(subFolder):
                    stack.append(subFolder)
                case let .file(fileVM):
                    filePaths.insert(fileVM.standardizedFullPath)
                    fileViewModels.append(fileVM)
                }
            }
        }
        return (folderPaths, filePaths, fileViewModels)
    }

    @MainActor
    func pruneRemovedFilesFromSelectionAndCodemap(_ files: [FileViewModel]) {
        guard !files.isEmpty else { return }
        var uniqueFilesByID: [UUID: FileViewModel] = [:]
        for file in files {
            uniqueFilesByID[file.id] = file
        }
        let uniqueFiles = Array(uniqueFilesByID.values)
        let fileIDs = Set(uniqueFiles.map(\.id))
        var shouldRebuildSelectionSliceSnapshot = removeSelectedIDs(fileIDs)
        if !fileIDs.isDisjoint(with: autoCodemapFileIDs) {
            autoCodemapFileIDs.subtract(fileIDs)
            removeAutoCodemapFiles { fileIDs.contains($0.id) }
        }
        if !fileIDs.isDisjoint(with: manualCodemapFileIDs) {
            manualCodemapFileIDs.subtract(fileIDs)
            removeManualCodemapFiles { fileIDs.contains($0.id) }
        }
        for file in uniqueFiles {
            if removeSelectionSlices(forFileID: file.id) != nil {
                shouldRebuildSelectionSliceSnapshot = true
            }
            let rootKey = file.standardizedRootFolderPath
            let relativeKey = file.standardizedRelativePath
            if currentSlicesByRoot[rootKey]?[relativeKey] != nil {
                currentSlicesByRoot[rootKey]?[relativeKey] = nil
                if currentSlicesByRoot[rootKey]?.isEmpty == true {
                    currentSlicesByRoot.removeValue(forKey: rootKey)
                }
                shouldRebuildSelectionSliceSnapshot = true
            }
            sliceRebaseTasksByFullPath[file.standardizedFullPath]?.cancel()
            sliceRebaseTasksByFullPath.removeValue(forKey: file.standardizedFullPath)
            sliceRebaseTaskIDsByFullPath.removeValue(forKey: file.standardizedFullPath)
            sliceRebaseSourceSnapshotByFullPath.removeValue(forKey: file.standardizedFullPath)
            sliceRebaseCommitTasksByFullPath[file.standardizedFullPath]?.cancel()
            sliceRebaseCommitTasksByFullPath.removeValue(forKey: file.standardizedFullPath)
            sliceRebaseCommitIDsByFullPath.removeValue(forKey: file.standardizedFullPath)
            noSlicesKnownRevisionByFullPath.removeValue(forKey: file.standardizedFullPath)
        }
        if shouldRebuildSelectionSliceSnapshot {
            requestSelectionSliceSnapshotRebuild(reason: "selection.slicesSnapshot")
        }
    }

    @MainActor
    func performBatchedIncrementalRemovedSubtreeCleanup(
        _ removedSubtrees: [RemovedFolderSubtree],
        rootKey: String
    ) -> IncrementalRemovedSubtreeCleanupOutcome {
        guard !removedSubtrees.isEmpty else {
            return IncrementalRemovedSubtreeCleanupOutcome(
                succeeded: true,
                removedFolderCount: 0,
                removedFileCount: 0,
                usedFallbackGlobalScan: false,
                descendantLookupCount: 0
            )
        }

        let signpost = RepoFileReplayPerf.begin("batchedRemovedSubtreeCleanup")
        defer { RepoFileReplayPerf.end("batchedRemovedSubtreeCleanup", signpost) }

        var snapshotFolderPaths: Set<String> = []
        var snapshotFilePaths: Set<String> = []
        var snapshotFileViewModels: [FileViewModel] = []
        var removedRootFolderPaths: Set<String> = []

        for removed in removedSubtrees {
            let subtreeSnapshot = collectSubtreeSnapshot(from: removed.removedFolder)
            snapshotFolderPaths.formUnion(subtreeSnapshot.folderPaths)
            snapshotFilePaths.formUnion(subtreeSnapshot.filePaths)
            snapshotFileViewModels.append(contentsOf: subtreeSnapshot.fileViewModels)
            removedRootFolderPaths.insert(removed.removedFolderFullPath)
        }

        let indexedDescendants = fileHierarchyIndex.ownedDescendantPaths(
            forRootKey: rootKey,
            underFolderPaths: removedRootFolderPaths
        )
        guard snapshotFolderPaths == indexedDescendants.folderPaths,
              snapshotFilePaths == indexedDescendants.filePaths
        else {
            let indexedFileViewModels = indexedDescendants.filePaths.compactMap {
                fileHierarchyIndex.filesByFullPath[$0]
            }
            pruneRemovedFilesFromSelectionAndCodemap(snapshotFileViewModels + indexedFileViewModels)
            return IncrementalRemovedSubtreeCleanupOutcome(
                succeeded: false,
                removedFolderCount: max(snapshotFolderPaths.count, indexedDescendants.folderPaths.count),
                removedFileCount: max(snapshotFilePaths.count, indexedDescendants.filePaths.count),
                usedFallbackGlobalScan: indexedDescendants.usedFallbackGlobalScan,
                descendantLookupCount: indexedDescendants.scanInvocationCount
            )
        }
        pruneRemovedFilesFromSelectionAndCodemap(snapshotFileViewModels)
        fileHierarchyIndex.removeSubtreeEntries(
            forRootKey: rootKey,
            folderPaths: snapshotFolderPaths,
            filePaths: snapshotFilePaths
        )
        return IncrementalRemovedSubtreeCleanupOutcome(
            succeeded: true,
            removedFolderCount: snapshotFolderPaths.count,
            removedFileCount: snapshotFilePaths.count,
            usedFallbackGlobalScan: indexedDescendants.usedFallbackGlobalScan,
            descendantLookupCount: indexedDescendants.scanInvocationCount
        )
    }

    @MainActor
    private func performIncrementalRemovedSubtreeCleanup(
        _ removed: RemovedFolderSubtree,
        rootKey: String
    ) -> IncrementalRemovedSubtreeCleanupOutcome {
        performBatchedIncrementalRemovedSubtreeCleanup([removed], rootKey: rootKey)
    }

    @MainActor
    func scheduleSliceRebasesForModifiedFiles(_ requests: [ReplaySliceRebaseRequest]) {
        guard !requests.isEmpty else { return }
        for request in requests {
            scheduleSliceRebaseForModifiedFile(
                request.file,
                relativePath: request.relativePath,
                sourceSnapshot: request.sourceSnapshot
            )
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────
}
