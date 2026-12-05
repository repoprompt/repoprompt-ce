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

package extension WorkspaceFileContextStore {
    func file(rootID: UUID, relativePath: String) -> WorkspaceFileRecord? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let key = StandardizedPath.relative(relativePath)
        guard let fileID = state.fileIDsByRelativePath[key] else { return nil }
        return filesByID[fileID]
    }

    func folder(rootID: UUID, relativePath: String) -> WorkspaceFolderRecord? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let key = StandardizedPath.relative(relativePath)
        guard let folderID = state.folderIDsByRelativePath[key] else { return nil }
        return foldersByID[folderID]
    }

    func cachedSearchContentSnapshot(
        for expectedRecord: WorkspaceFileRecord
    ) async -> FileSearchContentSnapshot {
        guard publishedSeededAuthorityIsQueryable(rootID: expectedRecord.rootID) else {
            return staleSearchContentSnapshot(for: expectedRecord)
        }
        guard let current = file(
            rootID: expectedRecord.rootID,
            relativePath: expectedRecord.standardizedRelativePath
        ), current.id == expectedRecord.id else {
            return staleSearchContentSnapshot(for: expectedRecord)
        }
        let epoch = searchContentInvalidationEpochsByFileID[current.id] ?? 0
        let cacheKey = WorkspaceSearchContentCacheKey(
            rootID: current.rootID,
            fileID: current.id,
            standardizedRelativePath: current.standardizedRelativePath
        )
        guard let cached = await searchDecodedContentCache.cachedSnapshot(
            for: cacheKey,
            invalidationEpoch: epoch
        ), searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
            return staleSearchContentSnapshot(for: current)
        }
        if let state = rootStatesByID[current.rootID] {
            retainSliceRebaseSource(
                content: cached.content,
                modificationDate: cached.modificationDate,
                file: current,
                rootLifetimeID: state.lifetimeID
            )
        }
        return FileSearchContentSnapshot(
            content: cached.content,
            contentRevision: cached.revision,
            modificationDate: cached.modificationDate,
            isFresh: true
        )
    }

    internal func searchContentSnapshot(
        for expectedRecord: WorkspaceFileRecord,
        freshnessPolicy: FileContentFreshnessPolicy = .validateDiskMetadata
    ) async throws -> FileSearchContentSnapshot {
        try await requirePublishedSeededAuthorityFresh(rootID: expectedRecord.rootID)
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            guard let state = rootStatesByID[expectedRecord.rootID],
                  let current = file(rootID: expectedRecord.rootID, relativePath: expectedRecord.standardizedRelativePath),
                  current.id == expectedRecord.id
            else {
                return staleSearchContentSnapshot(for: expectedRecord)
            }

            let service = state.service
            let epoch = searchContentInvalidationEpochsByFileID[current.id] ?? 0
            let cacheKey = WorkspaceSearchContentCacheKey(
                rootID: current.rootID,
                fileID: current.id,
                standardizedRelativePath: current.standardizedRelativePath
            )
            if case .cachedMetadata = freshnessPolicy,
               let cached = await searchDecodedContentCache.cachedSnapshot(
                   for: cacheKey,
                   invalidationEpoch: epoch
               )
            {
                guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                    if attempt == 0 { continue }
                    return staleSearchContentSnapshot(for: current)
                }
                retainSliceRebaseSource(
                    content: cached.content,
                    modificationDate: cached.modificationDate,
                    file: current,
                    rootLifetimeID: state.lifetimeID
                )
                try await requirePublishedSeededAuthorityFresh(rootID: current.rootID)
                return FileSearchContentSnapshot(
                    content: cached.content,
                    contentRevision: cached.revision,
                    modificationDate: cached.modificationDate,
                    isFresh: true
                )
            }
            let fingerprint: FileContentFingerprint
            do {
                fingerprint = try await service.contentFingerprint(
                    ofRelativePath: current.standardizedRelativePath,
                    workloadClass: .contentSearch,
                    schedulerOwnerID: searchContentSchedulerOwnerID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return staleSearchContentSnapshot(for: current)
            } catch {
                return staleSearchContentSnapshot(for: current)
            }

            guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                if attempt == 0 { continue }
                return staleSearchContentSnapshot(for: current)
            }

            let schedulerOwnerID = searchContentSchedulerOwnerID
            do {
                let cached = try await searchDecodedContentCache.snapshot(
                    for: cacheKey,
                    fingerprint: fingerprint,
                    invalidationEpoch: epoch
                ) {
                    try await service.loadValidatedContent(
                        ofRelativePath: current.standardizedRelativePath,
                        expectedFingerprint: fingerprint,
                        workloadClass: .contentSearch,
                        schedulerOwnerID: schedulerOwnerID
                    )
                }
                guard let cached else {
                    if attempt == 0 { continue }
                    return staleSearchContentSnapshot(for: current)
                }
                guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                    if attempt == 0 { continue }
                    return staleSearchContentSnapshot(for: current)
                }
                retainSliceRebaseSource(
                    content: cached.content,
                    modificationDate: cached.modificationDate,
                    file: current,
                    rootLifetimeID: state.lifetimeID
                )
                try await requirePublishedSeededAuthorityFresh(rootID: current.rootID)
                return FileSearchContentSnapshot(
                    content: cached.content,
                    contentRevision: cached.revision,
                    modificationDate: cached.modificationDate,
                    isFresh: true
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileContentValidationError.fingerprintChanged {
                if attempt == 0 { continue }
                return staleSearchContentSnapshot(for: current)
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return staleSearchContentSnapshot(for: current)
            } catch {
                return staleSearchContentSnapshot(for: current)
            }
        }
        return staleSearchContentSnapshot(for: expectedRecord)
    }

    func interactiveReadSnapshot(
        for expectedRecord: WorkspaceFileRecord
    ) async throws -> WorkspaceInteractiveReadSnapshot? {
        try await FileSystemService.withContentReadForegroundActivity(kind: .interactiveRead) {
            try await self.interactiveReadSnapshotWithinForegroundActivity(for: expectedRecord)
        }
    }

    internal func interactiveReadSnapshotWithinForegroundActivity(
        for expectedRecord: WorkspaceFileRecord
    ) async throws -> WorkspaceInteractiveReadSnapshot? {
        try await requirePublishedSeededAuthorityFresh(rootID: expectedRecord.rootID)
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            guard let state = rootStatesByID[expectedRecord.rootID],
                  let current = file(
                      rootID: expectedRecord.rootID,
                      relativePath: expectedRecord.standardizedRelativePath
                  ),
                  current.id == expectedRecord.id
            else {
                return nil
            }

            let service = state.service
            let epoch = searchContentInvalidationEpochsByFileID[current.id] ?? 0
            let cacheKey = WorkspaceInteractiveReadCacheKey(
                rootID: current.rootID,
                rootLifetimeID: state.lifetimeID,
                fileID: current.id,
                standardizedRelativePath: current.standardizedRelativePath
            )
            let fingerprint: FileContentFingerprint
            do {
                fingerprint = try await service.contentFingerprint(
                    ofRelativePath: current.standardizedRelativePath,
                    workloadClass: .interactiveRead,
                    schedulerOwnerID: interactiveReadSchedulerOwnerID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return nil
            } catch {
                return nil
            }

            #if DEBUG
                if let handler = interactiveReadFingerprintDidResolveHandler { await handler() }
            #endif

            guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                if attempt == 0 { continue }
                return nil
            }

            let schedulerOwnerID = interactiveReadSchedulerOwnerID
            do {
                let cached = try await interactiveReadCache.snapshot(
                    for: cacheKey,
                    fingerprint: fingerprint,
                    invalidationEpoch: epoch
                ) {
                    let loaded = try await service.loadValidatedContent(
                        ofRelativePath: current.standardizedRelativePath,
                        expectedFingerprint: fingerprint,
                        workloadClass: .interactiveRead,
                        schedulerOwnerID: schedulerOwnerID
                    )
                    guard let content = loaded.content else { return nil }
                    return await WorkspaceInteractiveReadProcessor.prepareOffActor(content)
                }
                guard let preparedContent = cached.preparedContent else {
                    if attempt == 0 { continue }
                    return nil
                }
                guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                    if attempt == 0 { continue }
                    return nil
                }
                retainSliceRebaseSource(
                    content: preparedContent.linesWithEndings.joined(),
                    modificationDate: fingerprint.modificationDate,
                    file: current,
                    rootLifetimeID: state.lifetimeID
                )
                try await requirePublishedSeededAuthorityFresh(rootID: current.rootID)
                return WorkspaceInteractiveReadSnapshot(
                    preparedContent: preparedContent,
                    cacheHit: cached.cacheHit
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileContentValidationError.fingerprintChanged {
                if attempt == 0 { continue }
                return nil
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return nil
            } catch {
                return nil
            }
        }
        return nil
    }

    internal func clearSearchDecodedContentCache() async {
        await searchDecodedContentCache.clear()
        await interactiveReadCache.clear()
        await tokenAccountingActor.clear()
        clearSliceRebaseSources()
    }

    private struct TokenAccountingStoreSnapshot {
        let fileIdentity: TokenAccountingFileIdentity
        let invalidationEpoch: UInt64
        let rootLifetimeID: UUID
    }

    private func tokenAccountingSnapshot(forFileID fileID: UUID) -> TokenAccountingStoreSnapshot? {
        guard let file = filesByID[fileID],
              let state = rootStatesByID[file.rootID],
              state.fileIDsByRelativePath[file.standardizedRelativePath] == file.id
        else { return nil }
        return TokenAccountingStoreSnapshot(
            fileIdentity: TokenAccountingFileIdentity(
                rootID: file.rootID,
                fileID: file.id,
                standardizedRelativePath: file.standardizedRelativePath
            ),
            invalidationEpoch: searchContentInvalidationEpochsByFileID[file.id] ?? 0,
            rootLifetimeID: state.lifetimeID
        )
    }

    private func tokenAccountingSnapshotIsCurrent(_ snapshot: TokenAccountingStoreSnapshot) -> Bool {
        guard let file = filesByID[snapshot.fileIdentity.fileID],
              let state = rootStatesByID[snapshot.fileIdentity.rootID],
              state.lifetimeID == snapshot.rootLifetimeID,
              file.standardizedRelativePath == snapshot.fileIdentity.standardizedRelativePath,
              state.fileIDsByRelativePath[file.standardizedRelativePath] == file.id
        else { return false }
        return (searchContentInvalidationEpochsByFileID[file.id] ?? 0) == snapshot.invalidationEpoch
    }

    /// Computes or retrieves an incremental token count for `fileID` off the store actor mailbox,
    /// revalidating file/root currentness before returning so stale counts are discarded.
    func tokenCount(
        forFileID fileID: UUID,
        content: String,
        priority: TokenAccountingPriority = .demand
    ) async throws -> TokenAccountingDisposition {
        guard let snapshot = tokenAccountingSnapshot(forFileID: fileID) else {
            return .stale
        }
        let disposition = try await tokenAccountingActor.countTokens(
            for: snapshot.fileIdentity,
            content: content,
            invalidationEpoch: snapshot.invalidationEpoch,
            priority: priority
        )
        guard case .ready = disposition else {
            return .stale
        }
        guard tokenAccountingSnapshotIsCurrent(snapshot) else {
            let currentEpoch = searchContentInvalidationEpochsByFileID[snapshot.fileIdentity.fileID]
                ?? snapshot.invalidationEpoch &+ 1
            await tokenAccountingActor.invalidate(
                snapshot.fileIdentity,
                through: max(currentEpoch, snapshot.invalidationEpoch &+ 1)
            )
            return .stale
        }
        return disposition
    }

    /// Computes or retrieves incremental token counts for a batch of loaded file contents off the
    /// store actor mailbox, revalidating each entry against current catalog and invalidation epochs.
    func tokenCounts(
        for entries: [(fileID: UUID, content: String)],
        priority: TokenAccountingPriority = .demand
    ) async throws -> [UUID: TokenAccountingDisposition] {
        guard !entries.isEmpty else { return [:] }
        var snapshotsByFileID: [UUID: TokenAccountingStoreSnapshot] = [:]
        var items: [TokenAccountingBatchItem] = []
        items.reserveCapacity(entries.count)
        var results: [UUID: TokenAccountingDisposition] = [:]
        results.reserveCapacity(entries.count)

        for (fileID, content) in entries {
            guard let snapshot = tokenAccountingSnapshot(forFileID: fileID) else {
                results[fileID] = .stale
                continue
            }
            snapshotsByFileID[fileID] = snapshot
            items.append(TokenAccountingBatchItem(
                fileIdentity: snapshot.fileIdentity,
                content: content,
                invalidationEpoch: snapshot.invalidationEpoch
            ))
        }

        guard !items.isEmpty else { return results }
        let batchResults = try await tokenAccountingActor.countBatch(items, priority: priority)
        for (fileID, disposition) in batchResults {
            guard let snapshot = snapshotsByFileID[fileID],
                  case .ready = disposition
            else {
                results[fileID] = .stale
                continue
            }
            if tokenAccountingSnapshotIsCurrent(snapshot) {
                results[fileID] = disposition
            } else {
                let currentEpoch = searchContentInvalidationEpochsByFileID[snapshot.fileIdentity.fileID]
                    ?? snapshot.invalidationEpoch &+ 1
                await tokenAccountingActor.invalidate(
                    snapshot.fileIdentity,
                    through: max(currentEpoch, snapshot.invalidationEpoch &+ 1)
                )
                results[fileID] = .stale
            }
        }
        return results
    }

    /// Returns the currently cached incremental token count for `fileID` if still current.
    func cachedTokenCount(forFileID fileID: UUID) async -> TokenAccountingCountResult? {
        guard let snapshot = tokenAccountingSnapshot(forFileID: fileID) else {
            return nil
        }
        let cached = await tokenAccountingActor.cachedTokenCount(
            for: snapshot.fileIdentity,
            minimumInvalidationEpoch: snapshot.invalidationEpoch
        )
        guard let cached, tokenAccountingSnapshotIsCurrent(snapshot) else {
            return nil
        }
        return cached
    }

    /// Schedules background `.utility` token counting for `fileID` without blocking the store mailbox.
    @discardableResult
    func scheduleBackgroundTokenCount(
        forFileID fileID: UUID,
        content: String
    ) async -> Task<TokenAccountingDisposition, Never>? {
        guard let snapshot = tokenAccountingSnapshot(forFileID: fileID) else {
            return nil
        }
        return await tokenAccountingActor.scheduleBackgroundCount(
            for: snapshot.fileIdentity,
            content: content,
            invalidationEpoch: snapshot.invalidationEpoch
        )
    }

    func readContentPrefix(
        rootID: UUID,
        relativePath: String,
        maximumBytes: Int,
        workloadClass: ContentReadWorkloadClass = .unspecified
    ) async throws -> FileContentPrefix? {
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        let state = try state(for: rootID)
        let result = try await state.service.loadContentPrefix(
            ofRelativePath: StandardizedPath.relative(relativePath),
            maximumBytes: maximumBytes,
            workloadClass: workloadClass
        )
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        return result
    }

    /// - Parameter authorityDeadline: An edit's pre-write deadline for its original-file read.
    ///   Expiry at either authority check or during the Git-sync wait throws
    ///   `WorkspaceSeededAuthorityWaitTimeout` before any mutation could have started.
    func readContent(
        rootID: UUID,
        relativePath: String,
        workloadClass: ContentReadWorkloadClass = .unspecified,
        authorityDeadline: MCPDomainAdmissionDeadline? = nil
    ) async throws -> String? {
        try await requirePublishedSeededAuthorityFresh(
            rootID: rootID,
            editDeadline: authorityDeadline,
            phase: "before_read"
        )
        let state = try state(for: rootID)
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.ReadFile.storeReadContentEntered,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                workloadClass: workloadClass.rawValue,
                rootToken: state.service.diagnosticRootToken.uuidString
            )
        )
        let forwardState = EditFlowPerf.begin(
            EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
            EditFlowPerf.Dimensions(workloadClass: workloadClass.rawValue)
        )
        do {
            let content = try await state.service.loadContent(
                ofRelativePath: StandardizedPath.relative(relativePath),
                workloadClass: workloadClass
            )
            try await requirePublishedSeededAuthorityFresh(
                rootID: rootID,
                editDeadline: authorityDeadline,
                phase: "after_read"
            )
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: "returned", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: "returned",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            return content
        } catch {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: error is CancellationError ? "cancelled" : "error", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: error is CancellationError ? "cancelled" : "error",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            throw error
        }
    }

    func readValidatedContentSnapshot(
        rootID: UUID,
        relativePath: String,
        workloadClass: ContentReadWorkloadClass = .unspecified
    ) async throws -> ValidatedFileContentSnapshot {
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let fingerprint = try await state.service.contentFingerprint(ofRelativePath: standardizedRelativePath)
        let result = try await state.service.loadValidatedContent(
            ofRelativePath: standardizedRelativePath,
            expectedFingerprint: fingerprint,
            workloadClass: workloadClass
        )
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        return result
    }

    func readContentWithDate(
        rootID: UUID,
        relativePath: String,
        workloadClass: ContentReadWorkloadClass = .unspecified
    ) async throws -> (content: String?, modificationDate: Date) {
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        let state = try state(for: rootID)
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.ReadFile.storeReadContentEntered,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                workloadClass: workloadClass.rawValue,
                rootToken: state.service.diagnosticRootToken.uuidString
            )
        )
        let forwardState = EditFlowPerf.begin(
            EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
            EditFlowPerf.Dimensions(workloadClass: workloadClass.rawValue)
        )
        do {
            let loaded = try await state.service.loadContentWithDate(
                ofRelativePath: StandardizedPath.relative(relativePath),
                workloadClass: workloadClass
            )
            try await requirePublishedSeededAuthorityFresh(rootID: rootID)
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: "returned", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: "returned",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            return loaded
        } catch {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: error is CancellationError ? "cancelled" : "error", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: error is CancellationError ? "cancelled" : "error",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            throw error
        }
    }

    func fileExistsOnDisk(rootID: UUID, relativePath: String) async throws -> Bool {
        let state = try state(for: rootID)
        return await state.service.fileExistsOnDisk(relativePath: StandardizedPath.relative(relativePath))
    }

    func fileModificationDate(rootID: UUID, relativePath: String) async throws -> Date {
        let state = try state(for: rootID)
        return try await state.service.getFileModificationDate(atRelativePath: StandardizedPath.relative(relativePath))
    }

    func itemModificationDateIfAvailable(rootID: UUID, relativePath: String) async throws -> Date? {
        let state = try state(for: rootID)
        return await state.service.getItemModificationDateIfAvailable(atRelativePath: StandardizedPath.relative(relativePath))
    }

    func refreshIgnoreRules(rootID: UUID) async throws {
        let state = try state(for: rootID)
        try await state.service.refreshIgnoreRules()
    }

    func fullPath(rootID: UUID, relativePath: String) async -> String? {
        guard let state = rootStatesByID[rootID] else { return nil }
        return await state.service.fullPath(forRelativePath: StandardizedPath.relative(relativePath))
    }

    func codemapAutomaticSelectionSourceIdentities(
        forFileIDs sourceFileIDs: [UUID],
        rootScope: WorkspaceLookupRootScope
    ) -> [WorkspaceCodemapAutomaticSelectionSourceIdentity] {
        let allowedRootIDs = Set(rootsForPathLookup(scope: rootScope).map(\.id))
        var seenFileIDs = Set<UUID>()
        return sourceFileIDs.compactMap { fileID in
            guard seenFileIDs.insert(fileID).inserted,
                  let file = filesByID[fileID],
                  allowedRootIDs.contains(file.rootID),
                  isDiscoverableFileID(fileID),
                  let state = rootStatesByID[file.rootID],
                  state.fileIDsByRelativePath[file.standardizedRelativePath] == fileID,
                  catalogGenerationsByRootID[file.rootID] != nil
            else { return nil }
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: file.rootID,
                rootLifetimeID: state.lifetimeID
            )
            guard let session = codemapSessionsByRootEpoch[rootEpoch],
                  codemapAuthorityIsCurrent(session.authority)
            else { return nil }
            let requestGeneration = session.pathGenerationsByRelativePath[file.standardizedRelativePath]
                ?? session.authority.ingressGeneration
            return WorkspaceCodemapAutomaticSelectionSourceIdentity(
                rootEpoch: rootEpoch,
                fileID: fileID,
                catalogGeneration: session.authority.catalogGeneration,
                requestGeneration: requestGeneration
            )
        }
    }

    internal func codemapOperationPresentationCandidates(
        forFileIDs fileIDs: [UUID],
        rootScope: WorkspaceLookupRootScope,
        logicalRootDisplayNamesByRootID: [UUID: String] = [:],
        includeCompleteRootCatalogs: Bool = false
    ) -> WorkspaceCodemapOperationCandidateCollection {
        #if DEBUG
            codemapPresentationCandidateRequestCountForTesting += 1
        #endif
        let scopedRoots = rootsForPathLookup(scope: rootScope)
        let allowedRootIDs = Set(scopedRoots.map(\.id))
        let defaultRootLabels = WorkspaceLogicalRootIdentity.labels(for: scopedRoots.compactMap { root in
            guard let state = rootStatesByID[root.id] else { return nil }
            return WorkspaceLogicalRootIdentity.RootDescriptor(
                physicalRootID: root.id,
                rootEpoch: WorkspaceCodemapRootEpoch(
                    rootID: root.id,
                    rootLifetimeID: state.lifetimeID
                ),
                preferredName: root.name
            )
        })
        let effectiveRootLabels = defaultRootLabels.merging(logicalRootDisplayNamesByRootID) {
            _, supplied in supplied
        }
        var seenFileIDs = Set<UUID>()
        var candidates: [WorkspaceCodemapOperationPresentationCandidate] = []
        var issues: [WorkspaceCodemapOperationCandidateIssue] = []

        for fileID in fileIDs where seenFileIDs.insert(fileID).inserted {
            guard let file = filesByID[fileID], isDiscoverableFileID(fileID) else {
                issues.append(.fileNotCataloged(fileID))
                continue
            }
            guard allowedRootIDs.contains(file.rootID) else {
                issues.append(.fileOutsideRootScope(fileID))
                continue
            }
            guard let state = rootStatesByID[file.rootID],
                  state.fileIDsByRelativePath[file.standardizedRelativePath] == fileID,
                  let catalogGeneration = catalogGenerationsByRootID[file.rootID]
            else {
                issues.append(.fileNotCataloged(fileID))
                continue
            }
            guard let logicalPath = WorkspaceCodemapLogicalPresentationPath(
                rootDisplayName: effectiveRootLabels[file.rootID] ?? state.root.name,
                standardizedRelativePath: file.standardizedRelativePath
            ) else {
                issues.append(.logicalPathUnavailable(fileID))
                continue
            }
            candidates.append(WorkspaceCodemapOperationPresentationCandidate(
                fileID: fileID,
                rootEpoch: WorkspaceCodemapRootEpoch(
                    rootID: file.rootID,
                    rootLifetimeID: state.lifetimeID
                ),
                catalogGeneration: catalogGeneration,
                logicalPath: logicalPath
            ))
        }

        candidates.sort {
            if $0.logicalPath.displayPath != $1.logicalPath.displayPath {
                return $0.logicalPath.displayPath.utf8.lexicographicallyPrecedes(
                    $1.logicalPath.displayPath.utf8
                )
            }
            return $0.fileID.uuidString < $1.fileID.uuidString
        }
        let completeRootCatalogs: [WorkspaceCodemapOperationCompleteRootCatalogReceipt]
        if includeCompleteRootCatalogs {
            completeRootCatalogs = rootsForPathLookup(scope: rootScope).compactMap { root in
                guard let state = rootStatesByID[root.id],
                      let catalogGeneration = catalogGenerationsByRootID[root.id]
                else { return nil }
                let supportedFileIDs = state.fileIDsByRelativePath.values.filter { fileID in
                    guard isDiscoverableFileID(fileID), let file = filesByID[fileID] else { return false }
                    let fileExtension = (file.name as NSString).pathExtension
                    return SyntaxManager.supportsCodeMap(fileExtension: fileExtension)
                }.sorted { $0.uuidString < $1.uuidString }
                return WorkspaceCodemapOperationCompleteRootCatalogReceipt(
                    rootEpoch: WorkspaceCodemapRootEpoch(
                        rootID: root.id,
                        rootLifetimeID: state.lifetimeID
                    ),
                    catalogGeneration: catalogGeneration,
                    supportedFileIDs: supportedFileIDs
                )
            }.sorted { codemapRootEpochPrecedes($0.rootEpoch, $1.rootEpoch) }
            let requestedCandidateIDs = Set(candidates.map(\.fileID))
            let missingFileIDs = completeRootCatalogs.flatMap(\.supportedFileIDs)
                .filter { !requestedCandidateIDs.contains($0) }
            if !missingFileIDs.isEmpty {
                issues.append(.incompleteRootSet(missingFileIDs: missingFileIDs))
            }
        } else {
            completeRootCatalogs = []
        }
        issues.sort { candidateIssueSortKey($0) < candidateIssueSortKey($1) }
        return WorkspaceCodemapOperationCandidateCollection(
            candidates: candidates,
            issues: issues,
            completeRootCatalogs: completeRootCatalogs
        )
    }

    internal func candidateIssueSortKey(
        _ issue: WorkspaceCodemapOperationCandidateIssue
    ) -> String {
        switch issue {
        case let .fileNotCataloged(fileID):
            "0:file_not_cataloged:\(fileID.uuidString)"
        case let .fileOutsideRootScope(fileID):
            "1:file_outside_root_scope:\(fileID.uuidString)"
        case let .logicalPathUnavailable(fileID):
            "2:logical_path_unavailable:\(fileID.uuidString)"
        case let .incompleteRootSet(missingFileIDs):
            "3:incomplete_root_set:\(missingFileIDs.map(\.uuidString).sorted().joined(separator: ","))"
        }
    }

    internal func automaticCodemapSelectionSourceLimit() -> Int {
        selectionGraphQueryBudgetPolicy.maximumRawSourceCount
    }

    internal func codemapAutomaticSelectionRootScopeEpochs(
        _ rootScope: WorkspaceLookupRootScope
    ) -> [WorkspaceCodemapRootEpoch] {
        rootsForPathLookup(scope: rootScope).compactMap { root in
            guard let state = rootStatesByID[root.id] else { return nil }
            return WorkspaceCodemapRootEpoch(rootID: root.id, rootLifetimeID: state.lifetimeID)
        }.sorted(by: workspaceCodemapRootEpochPrecedes)
    }

    internal func resolveAutomaticCodemapSelection(
        sources: [WorkspaceCodemapAutomaticSelectionSourceIdentity],
        rootScope: WorkspaceLookupRootScope
    ) async throws -> WorkspaceCodemapAutomaticSelectionResult {
        try Task.checkCancellation()
        let policy = selectionGraphQueryBudgetPolicy
        guard !sources.isEmpty else {
            return WorkspaceCodemapAutomaticSelectionResult(
                roots: [],
                aggregateCoverage: .unavailable([.emptySources])
            )
        }
        guard sources.count <= policy.maximumRawSourceCount else {
            let issue = WorkspaceCodemapAutomaticSelectionIssue.budget(.sourceLimit(
                attempted: sources.count,
                limit: policy.maximumRawSourceCount
            ))
            return WorkspaceCodemapAutomaticSelectionResult(
                roots: [],
                aggregateCoverage: .unavailable([issue])
            )
        }

        var seenSlots = Set<WorkspaceCodemapRootScopedFileSlot>()
        let uniqueSources = sources.filter {
            seenSlots.insert(WorkspaceCodemapRootScopedFileSlot(source: $0)).inserted
        }
        guard uniqueSources.count <= policy.maximumUniqueSourceCount else {
            let issue = WorkspaceCodemapAutomaticSelectionIssue.budget(.uniqueSourceLimit(
                attempted: uniqueSources.count,
                limit: policy.maximumUniqueSourceCount
            ))
            return WorkspaceCodemapAutomaticSelectionResult(
                roots: [],
                aggregateCoverage: .unavailable([issue])
            )
        }

        let rootScopeEpochs = codemapAutomaticSelectionRootScopeEpochs(rootScope)
        let allowedEpochs = Set(rootScopeEpochs)
        let sourcesByRoot = Dictionary(grouping: uniqueSources, by: \.rootEpoch)
        let orderedRoots = sourcesByRoot.keys.sorted(by: workspaceCodemapRootEpochPrecedes)
        guard orderedRoots.count <= policy.maximumRootCount else {
            let issue = WorkspaceCodemapAutomaticSelectionIssue.budget(.rootLimit(
                attempted: orderedRoots.count,
                limit: policy.maximumRootCount
            ))
            return WorkspaceCodemapAutomaticSelectionResult(
                roots: [],
                aggregateCoverage: .unavailable([issue])
            )
        }

        var rootResults: [WorkspaceCodemapAutomaticSelectionRootResult] = []
        var acceptedTargetCount = 0
        var acceptedResolutionCount = 0
        var acceptedFailureCount = 0
        var acceptedByteCount = 0

        for rootEpoch in orderedRoots {
            try Task.checkCancellation()
            let rootSources = (sourcesByRoot[rootEpoch] ?? []).sorted {
                if $0.fileID != $1.fileID { return $0.fileID.uuidString < $1.fileID.uuidString }
                return $0.requestGeneration < $1.requestGeneration
            }
            guard allowedEpochs.contains(rootEpoch),
                  let state = rootStatesByID[rootEpoch.rootID],
                  state.lifetimeID == rootEpoch.rootLifetimeID,
                  let session = codemapSessionsByRootEpoch[rootEpoch],
                  let engine = session.engine
            else {
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .unavailable,
                    targets: [],
                    sources: [],
                    issues: [.rootEpochChanged(rootEpoch)],
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
                continue
            }

            var validSources: [WorkspaceCodemapAutomaticSelectionSourceIdentity] = []
            var sourceIssues: [WorkspaceCodemapAutomaticSelectionIssue] = []
            for source in rootSources {
                guard source.catalogGeneration == session.authority.catalogGeneration,
                      let file = filesByID[source.fileID],
                      file.rootID == rootEpoch.rootID,
                      isDiscoverableFileID(source.fileID),
                      state.fileIDsByRelativePath[file.standardizedRelativePath] == source.fileID
                else {
                    sourceIssues.append(.sourceNotCataloged(source))
                    continue
                }
                let currentGeneration = session.pathGenerationsByRelativePath[file.standardizedRelativePath]
                    ?? session.authority.ingressGeneration
                guard currentGeneration == source.requestGeneration else {
                    sourceIssues.append(.sourceGenerationChanged(
                        source,
                        committedGeneration: currentGeneration
                    ))
                    continue
                }
                validSources.append(source)
            }
            guard !validSources.isEmpty else {
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .unavailable,
                    targets: [],
                    sources: [],
                    issues: sourceIssues.sorted(by: automaticSelectionIssuePrecedes),
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
                continue
            }

            // Same serving boundary as structure queries: a retained graph must not answer from a
            // committed snapshot whose root binding is no longer the one on disk.
            guard await engine.rootAuthorityIsCurrentForServing(rootEpoch: rootEpoch),
                  codemapSessionsByRootEpoch[rootEpoch]?.authority == session.authority,
                  let graph = await engine.selectionGraph(rootEpoch: rootEpoch)
            else {
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .pending,
                    targets: [],
                    sources: [],
                    issues: (sourceIssues + [.graphNotInitialized(rootEpoch)])
                        .sorted(by: automaticSelectionIssuePrecedes),
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
                continue
            }

            let remainingTargets = max(0, policy.maximumTargetCount - acceptedTargetCount)
            let remainingResolutions = max(0, policy.maximumResolutionCount - acceptedResolutionCount)
            let remainingFailures = max(0, policy.maximumReferenceFailureCount - acceptedFailureCount)
            let remainingBytes = max(0, policy.maximumByteCount - acceptedByteCount)
            let disposition = await graph.automaticSelectionLatest(.init(
                rootEpoch: rootEpoch,
                sources: validSources.map {
                    .init(fileID: $0.fileID, requestGeneration: $0.requestGeneration)
                },
                maximumTargetCount: remainingTargets,
                maximumResolutionCount: remainingResolutions,
                maximumReferenceFailureCount: remainingFailures,
                maximumByteCount: remainingBytes
            ))

            guard let currentSession = codemapSessionsByRootEpoch[rootEpoch],
                  currentSession.engine === engine,
                  currentSession.authority == session.authority,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else {
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .unavailable,
                    targets: [],
                    sources: [],
                    issues: [.rootEpochChanged(rootEpoch)],
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
                continue
            }

            switch disposition {
            case .pending:
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .pending,
                    targets: [],
                    sources: [],
                    issues: (sourceIssues + [.graphNotInitialized(rootEpoch)])
                        .sorted(by: automaticSelectionIssuePrecedes),
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
            case let .revoked(reason):
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .unavailable,
                    targets: [],
                    sources: [],
                    issues: (sourceIssues + [.graphRevoked(rootEpoch, reason)])
                        .sorted(by: automaticSelectionIssuePrecedes),
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
            case let .budget(reason):
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: .unavailable,
                    targets: [],
                    sources: [],
                    issues: (sourceIssues + [.budget(reason)])
                        .sorted(by: automaticSelectionIssuePrecedes),
                    coverage: nil,
                    graphTargetCount: 0,
                    graphResolutionCount: 0,
                    graphReferenceFailureCount: 0,
                    graphByteCount: 0,
                    receipt: nil
                ))
            case .cancelled:
                throw CancellationError()
            case let .ready(graphResult):
                var issues = sourceIssues
                for graphSource in graphResult.sources {
                    guard let source = validSources.first(where: { $0.fileID == graphSource.fileID }) else { continue }
                    switch graphSource.state {
                    case .covered:
                        break
                    case .pending:
                        issues.append(.sourcePending(source))
                    case .notIndexed:
                        issues.append(.sourceNotIndexed(source))
                    case .excluded:
                        issues.append(.sourceExcluded(source))
                    case .fenced:
                        issues.append(.sourceFenced(source))
                    case let .staleGeneration(_, committed):
                        issues.append(.sourceGenerationChanged(source, committedGeneration: committed))
                    }
                }
                if case .updatesPending = graphResult.freshness {
                    issues.append(.updatesPending(rootEpoch))
                }
                if graphResult.reconciling {
                    issues.append(.reconciling(rootEpoch))
                }

                var targets: [WorkspaceCodemapAutomaticSelectionTarget] = []
                for graphTarget in graphResult.targets {
                    guard let file = filesByID[graphTarget.fileID],
                          file.rootID == rootEpoch.rootID,
                          isDiscoverableFileID(file.id),
                          state.fileIDsByRelativePath[file.standardizedRelativePath] == file.id,
                          file.standardizedRelativePath == graphTarget.standardizedRelativePath
                    else {
                        issues.append(.targetNotCataloged(rootEpoch: rootEpoch, fileID: graphTarget.fileID))
                        continue
                    }
                    let currentGeneration = currentSession.pathGenerationsByRelativePath[file.standardizedRelativePath]
                        ?? currentSession.authority.ingressGeneration
                    guard currentGeneration == graphTarget.requestGeneration else {
                        issues.append(.targetGenerationChanged(rootEpoch: rootEpoch, fileID: graphTarget.fileID))
                        continue
                    }
                    guard let logicalPath = WorkspaceCodemapLogicalPresentationPath(
                        rootDisplayName: state.root.name,
                        standardizedRelativePath: file.standardizedRelativePath
                    ) else {
                        issues.append(.targetLogicalPathUnavailable(
                            rootEpoch: rootEpoch,
                            fileID: graphTarget.fileID
                        ))
                        continue
                    }
                    targets.append(.init(
                        rootEpoch: rootEpoch,
                        fileID: file.id,
                        catalogGeneration: currentSession.authority.catalogGeneration,
                        requestGeneration: currentGeneration,
                        logicalPath: logicalPath
                    ))
                }
                targets.sort(by: automaticSelectionTargetPrecedes)
                let seeds = validSources.map {
                    WorkspaceCodemapAutomaticSelectionGraphSeed(
                        fileID: $0.fileID,
                        requestGeneration: $0.requestGeneration
                    )
                }
                let affected = Set(seeds.map(\.fileID)).union(targets.map(\.fileID))
                let receiptDisposition = await graph.revalidate(
                    graphResult.receipt,
                    affectedFileIDs: affected
                )
                let rootReceipt: WorkspaceCodemapAutomaticSelectionRootReceipt?
                switch receiptDisposition {
                case .valid:
                    rootReceipt = WorkspaceCodemapAutomaticSelectionRootReceipt(
                        rootEpoch: rootEpoch,
                        graphReceipt: graphResult.receipt,
                        sources: seeds,
                        targets: targets
                    )
                case let .invalid(reason):
                    issues.append(.receiptInvalid(rootEpoch: rootEpoch, reason: reason))
                    rootReceipt = nil
                    targets.removeAll()
                case let .revoked(reason):
                    issues.append(.graphRevoked(rootEpoch, reason))
                    rootReceipt = nil
                    targets.removeAll()
                }

                if rootReceipt != nil {
                    acceptedTargetCount += targets.count
                    acceptedResolutionCount += graphResult.resolutionCount
                    acceptedFailureCount += graphResult.referenceFailureCount
                    acceptedByteCount += graphResult.materializedByteCount
                }
                let hasPendingSource = graphResult.sources.contains {
                    $0.state == .pending || $0.state == .notIndexed
                }
                let status: WorkspaceCodemapAutomaticSelectionStatus = if !targets.isEmpty, !issues.isEmpty {
                    .partial
                } else if hasPendingSource || graphResult.reconciling {
                    targets.isEmpty ? .pending : .partial
                } else if rootReceipt == nil {
                    .unavailable
                } else {
                    .ok
                }
                rootResults.append(WorkspaceCodemapAutomaticSelectionRootResult(
                    rootEpoch: rootEpoch,
                    status: status,
                    targets: targets,
                    sources: graphResult.sources,
                    issues: issues.sorted(by: automaticSelectionIssuePrecedes),
                    coverage: graphResult.coverage,
                    graphTargetCount: graphResult.targets.count,
                    graphResolutionCount: graphResult.resolutionCount,
                    graphReferenceFailureCount: graphResult.referenceFailureCount,
                    graphByteCount: graphResult.materializedByteCount,
                    receipt: rootReceipt
                ))
            }
        }

        let receiptRoots = rootResults.compactMap { result -> WorkspaceCodemapAutomaticSelectionRootReceipt? in
            guard !result.targets.isEmpty else { return nil }
            return result.receipt
        }
        let receipt = receiptRoots.isEmpty ? nil : WorkspaceCodemapAutomaticSelectionReceipt(
            rootScope: rootScope,
            rootScopeEpochs: rootScopeEpochs,
            roots: receiptRoots
        )
        return WorkspaceCodemapAutomaticSelectionResult(roots: rootResults, receipt: receipt)
    }

    func revalidateAutomaticCodemapSelection(
        _ receipt: WorkspaceCodemapAutomaticSelectionReceipt,
        rootScope: WorkspaceLookupRootScope
    ) async -> WorkspaceCodemapAutomaticSelectionRevalidation {
        let currentEpochs = codemapAutomaticSelectionRootScopeEpochs(rootScope)
        guard receipt.rootScope == rootScope, receipt.rootScopeEpochs == currentEpochs else {
            let issues: [WorkspaceCodemapAutomaticSelectionIssue] = [.rootScopeChanged]
            return WorkspaceCodemapAutomaticSelectionRevalidation(
                roots: receipt.roots.map { .invalid(rootEpoch: $0.rootEpoch, issues: issues) },
                validTargets: [],
                issues: issues
            )
        }

        var roots: [WorkspaceCodemapAutomaticSelectionRootRevalidation] = []
        var validTargets: [WorkspaceCodemapAutomaticSelectionTarget] = []
        var allIssues: [WorkspaceCodemapAutomaticSelectionIssue] = []
        for rootReceipt in receipt.roots.sorted(by: {
            workspaceCodemapRootEpochPrecedes($0.rootEpoch, $1.rootEpoch)
        }) {
            let rootEpoch = rootReceipt.rootEpoch
            // Accepting a receipt is a serving boundary of its own. The committed graph still
            // carries the authority it was built under, so an unannounced physical replacement can
            // only be observed by revalidating the root binding here as well.
            guard let state = rootStatesByID[rootEpoch.rootID],
                  state.lifetimeID == rootEpoch.rootLifetimeID,
                  let session = codemapSessionsByRootEpoch[rootEpoch],
                  let engine = session.engine,
                  await engine.rootAuthorityIsCurrentForServing(rootEpoch: rootEpoch),
                  codemapSessionsByRootEpoch[rootEpoch]?.authority == session.authority,
                  let graph = await engine.selectionGraph(rootEpoch: rootEpoch)
            else {
                let issues: [WorkspaceCodemapAutomaticSelectionIssue] = [.rootEpochChanged(rootEpoch)]
                roots.append(.invalid(rootEpoch: rootEpoch, issues: issues))
                allIssues.append(contentsOf: issues)
                continue
            }
            let graphDisposition = await graph.revalidate(
                rootReceipt.graphReceipt,
                affectedFileIDs: rootReceipt.affectedFileIDs
            )
            guard let currentSession = codemapSessionsByRootEpoch[rootEpoch],
                  currentSession.engine === engine,
                  currentSession.authority == session.authority
            else {
                let issues: [WorkspaceCodemapAutomaticSelectionIssue] = [.rootEpochChanged(rootEpoch)]
                roots.append(.invalid(rootEpoch: rootEpoch, issues: issues))
                allIssues.append(contentsOf: issues)
                continue
            }
            var issues: [WorkspaceCodemapAutomaticSelectionIssue] = []
            var rootWideFailure = false
            switch graphDisposition {
            case .valid:
                break
            case let .invalid(reason):
                rootWideFailure = true
                issues.append(.receiptInvalid(rootEpoch: rootEpoch, reason: reason))
            case let .revoked(reason):
                rootWideFailure = true
                issues.append(.graphRevoked(rootEpoch, reason))
            }
            for seed in rootReceipt.sources {
                guard let file = filesByID[seed.fileID],
                      file.rootID == rootEpoch.rootID,
                      state.fileIDsByRelativePath[file.standardizedRelativePath] == seed.fileID,
                      (
                          currentSession.pathGenerationsByRelativePath[file.standardizedRelativePath]
                              ?? currentSession.authority.ingressGeneration
                      ) == seed.requestGeneration
                else {
                    rootWideFailure = true
                    if let source = codemapAutomaticSelectionSourceIdentities(
                        forFileIDs: [seed.fileID],
                        rootScope: rootScope
                    ).first {
                        issues.append(.sourceGenerationChanged(source, committedGeneration: nil))
                    } else {
                        issues.append(.rootEpochChanged(rootEpoch))
                    }
                    continue
                }
            }
            var validRootTargets: [WorkspaceCodemapAutomaticSelectionTarget] = []
            if !rootWideFailure {
                for target in rootReceipt.targets {
                    guard let file = filesByID[target.fileID],
                          file.rootID == rootEpoch.rootID,
                          state.fileIDsByRelativePath[file.standardizedRelativePath] == target.fileID,
                          target.catalogGeneration == currentSession.authority.catalogGeneration,
                          target.logicalPath.standardizedRelativePath == file.standardizedRelativePath,
                          (
                              currentSession.pathGenerationsByRelativePath[file.standardizedRelativePath]
                                  ?? currentSession.authority.ingressGeneration
                          ) == target.requestGeneration
                    else {
                        issues.append(.targetGenerationChanged(
                            rootEpoch: rootEpoch,
                            fileID: target.fileID
                        ))
                        continue
                    }
                    validRootTargets.append(target)
                }
            }
            issues.sort(by: automaticSelectionIssuePrecedes)
            if rootWideFailure || (!rootReceipt.targets.isEmpty && validRootTargets.isEmpty) {
                roots.append(.invalid(rootEpoch: rootEpoch, issues: issues))
            } else {
                validRootTargets.sort(by: automaticSelectionTargetPrecedes)
                roots.append(.valid(rootEpoch: rootEpoch, targets: validRootTargets))
                validTargets.append(contentsOf: validRootTargets)
            }
            allIssues.append(contentsOf: issues)
        }
        validTargets.sort(by: automaticSelectionTargetPrecedes)
        allIssues.sort(by: automaticSelectionIssuePrecedes)
        return WorkspaceCodemapAutomaticSelectionRevalidation(
            roots: roots,
            validTargets: validTargets,
            issues: allIssues
        )
    }

    internal func requestAutomaticCodemapTargetWithOwnership(
        target: WorkspaceCodemapAutomaticSelectionTarget,
        rootReceipt: WorkspaceCodemapAutomaticSelectionRootReceipt,
        rootScope: WorkspaceLookupRootScope,
        priority: CodeMapArtifactBuildPriority = .background
    ) async -> WorkspaceCodemapArtifactDemandOwnedResult? {
        guard rootReceipt.rootEpoch == target.rootEpoch,
              rootReceipt.targets.contains(target)
        else { return nil }
        let receipt = WorkspaceCodemapAutomaticSelectionReceipt(
            rootScope: rootScope,
            rootScopeEpochs: codemapAutomaticSelectionRootScopeEpochs(rootScope),
            roots: [rootReceipt]
        )
        let revalidation = await revalidateAutomaticCodemapSelection(receipt, rootScope: rootScope)
        guard revalidation.validTargets.contains(target) else { return nil }
        let owned = await requestCodemapArtifactWithOwnership(forFileID: target.fileID, priority: priority)
        let ticket: WorkspaceCodemapArtifactDemandTicket? = switch owned.result {
        case let .pending(ticket): ticket
        case let .ready(ready): ready.ticket
        case .unavailable: nil
        }
        if let ticket,
           ticket.rootEpoch != target.rootEpoch ||
           ticket.fileID != target.fileID ||
           ticket.catalogGeneration != target.catalogGeneration ||
           ticket.requestGeneration != target.requestGeneration ||
           ticket.pathGeneration != target.requestGeneration
        {
            return nil
        }
        return owned
    }

    internal func currentCodemapAuthority(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> CodemapRootAuthority? {
        guard !codemapGenerationIsSuspended(rootEpoch: rootEpoch),
              let state = rootStatesByID[rootEpoch.rootID],
              state.lifetimeID == rootEpoch.rootLifetimeID
        else { return nil }
        if let session = codemapSessionsByRootEpoch[rootEpoch],
           codemapAuthorityMatchesLoadedRoot(session.authority)
        {
            return session.authority
        }
        if let launch = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch],
           codemapAuthorityMatchesLoadedRoot(launch.authority)
        {
            return launch.authority
        }
        if let flight = codemapEligibilityFlightsByRootEpoch[rootEpoch],
           codemapAuthorityMatchesLoadedRoot(flight.authority)
        {
            return flight.authority
        }
        if let completed = codemapCompletedEligibilityByRootEpoch[rootEpoch],
           codemapAuthorityMatchesLoadedRoot(completed.authority)
        {
            return completed.authority
        }
        if let retry = codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch],
           codemapAuthorityMatchesLoadedRoot(retry.authority)
        {
            return retry.authority
        }
        let generation = codemapAuthorityGenerationsByRootEpoch[rootEpoch] ?? 1
        guard generation > 0 else { return nil }
        codemapAuthorityGenerationsByRootEpoch[rootEpoch] = generation
        return CodemapRootAuthority(
            rootEpoch: rootEpoch,
            standardizedRootPath: state.root.standardizedFullPath,
            catalogGeneration: generation,
            ingressGeneration: generation
        )
    }

    internal func recordCodemapGraphIndexBuildStoreEvent(
        _ kind: CodemapGraphIndexBuildStoreEventKind,
        rootEpoch: WorkspaceCodemapRootEpoch,
        phase: WorkspaceCodemapGraphIndexLaunchPhase
    ) {
        #if DEBUG
            nextCodemapGraphIndexBuildStoreEventOrdinal &+= 1
            codemapGraphIndexBuildStoreEvents.append(CodemapGraphIndexBuildStoreEvent(
                ordinal: nextCodemapGraphIndexBuildStoreEventOrdinal,
                rootEpoch: rootEpoch,
                kind: kind,
                launchPhase: phase,
                uptimeNanoseconds: codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
            ))
            if codemapGraphIndexBuildStoreEvents.count > 2048 {
                codemapGraphIndexBuildStoreEvents.removeFirst(
                    codemapGraphIndexBuildStoreEvents.count - 2048
                )
            }
        #endif
    }

    internal func recordCodemapRootReadyForGraphIndexBuild(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        recordCodemapGraphIndexBuildStoreEvent(
            .rootInventoryAndSearchReady,
            rootEpoch: rootEpoch,
            phase: .notScheduled
        )
    }

    /// Records launch state and creates the background task only. Git eligibility, runtime,
    /// integration-route, manifest, CAS, source, and graph work all begin in the task body.
    internal func scheduleCodemapGraphIndexBuildAfterRootReady(
        rootEpoch: WorkspaceCodemapRootEpoch,
        retryAttempt: Int = 0
    ) {
        #if DEBUG
            guard codemapGraphIndexBuildLaunchPolicyForTesting == .enabled else { return }
        #endif
        // Legacy plain roots do no automatic Code Map work until the persisted opt-in is on.
        if codemapNonGitPolicyIsDisabled(rootEpoch: rootEpoch) {
            return
        }
        guard !codemapGenerationIsSuspended(rootEpoch: rootEpoch),
              !codemapRootWorkIsFenced(rootEpoch: rootEpoch),
              let authority = currentCodemapAuthority(rootEpoch: rootEpoch),
              codemapPreflightAuthorityIsCurrent(authority)
        else { return }
        if let existing = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch] {
            switch existing.phase {
            case .cancelled, .superseded, .transientRetry:
                break
            case .notScheduled, .eligibilityQueued, .setupJoining, .engineScheduling,
                 .handedOff, .terminalUnavailable, .retryExhausted:
                return
            }
        }

        let launchID = UUID()
        let createdUptimeNanoseconds = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
        codemapGraphIndexRetryExhaustionByRootEpoch.removeValue(forKey: rootEpoch)
        codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch] = CodemapGraphIndexBuildLaunch(
            id: launchID,
            authority: authority,
            retryAttempt: retryAttempt,
            phase: .eligibilityQueued,
            task: nil,
            createdUptimeNanoseconds: createdUptimeNanoseconds,
            phaseEnteredUptimeNanoseconds: createdUptimeNanoseconds
        )
        recordCodemapGraphIndexBuildStoreEvent(
            .scheduled,
            rootEpoch: rootEpoch,
            phase: .eligibilityQueued
        )
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            guard let self else { return }
            await runCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority
            )
        }
        guard var launch = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch],
              launch.id == launchID
        else {
            task.cancel()
            return
        }
        launch.task = task
        codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch] = launch
        publishCodemapRootStatusesIfChanged()
    }

    internal func runCodemapGraphIndexBuildLaunch(
        launchID: UUID,
        authority: CodemapRootAuthority
    ) async {
        #if DEBUG
            if let codemapGraphIndexBuildStartHandler {
                await codemapGraphIndexBuildStartHandler(authority.rootEpoch)
            }
        #endif
        guard !Task.isCancelled,
              codemapGraphIndexBuildLaunchIsCurrent(launchID: launchID, authority: authority)
        else {
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .cancelled
            )
            return
        }
        recordCodemapGraphIndexBuildStoreEvent(
            .started,
            rootEpoch: authority.rootEpoch,
            phase: .eligibilityQueued
        )

        let eligibility: CodemapEligibilityResolution = if let cached = cachedCodemapEligibility(authority: authority) {
            cached
        } else {
            await resolveCodemapEligibility(authority: authority)
        }
        guard !Task.isCancelled,
              codemapGraphIndexBuildLaunchIsCurrent(launchID: launchID, authority: authority)
        else {
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .cancelled
            )
            return
        }
        let eligibilityEvidence: WorkspaceCodemapRootEligibilityEvidence
        switch eligibility {
        case let .eligible(evidence):
            eligibilityEvidence = evidence
            recordCodemapGraphIndexBuildStoreEvent(
                .eligibilityEligible,
                rootEpoch: authority.rootEpoch,
                phase: .setupJoining
            )
        case let .terminal(reason):
            let unavailable = WorkspaceCodemapArtifactDemandUnavailableReason.rootTerminal(reason)
            installCodemapTerminalSetupDisposition(unavailable, authority: authority)
            let phase: WorkspaceCodemapGraphIndexLaunchPhase = .terminalUnavailable
            recordCodemapGraphIndexBuildStoreEvent(
                .eligibilityTerminal,
                rootEpoch: authority.rootEpoch,
                phase: phase
            )
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: phase
            )
            return
        case .transient:
            recordCodemapGraphIndexBuildStoreEvent(
                .eligibilityTransient,
                rootEpoch: authority.rootEpoch,
                phase: .transientRetry
            )
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .transientRetry
            )
            scheduleCodemapGraphIndexBuildRetry(
                launchID: launchID,
                authority: authority
            )
            return
        case .stale:
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .superseded
            )
            return
        case .cancelled:
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .cancelled
            )
            return
        }

        guard let setup = ensureCodemapSetupTask(
            authority: authority,
            evidence: eligibilityEvidence
        ) else {
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .superseded
            )
            return
        }
        updateCodemapGraphIndexBuildLaunchPhase(
            .setupJoining,
            launchID: launchID,
            authority: authority
        )
        recordCodemapGraphIndexBuildStoreEvent(
            .setupJoining,
            rootEpoch: authority.rootEpoch,
            phase: .setupJoining
        )
        let setupDisposition = await setup.value
        guard !Task.isCancelled,
              codemapGraphIndexBuildLaunchIsCurrent(launchID: launchID, authority: authority)
        else {
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .cancelled
            )
            return
        }
        guard case .ready = setupDisposition else {
            let retryable = codemapSetupDispositionIsRetryable(setupDisposition)
            let phase: WorkspaceCodemapGraphIndexLaunchPhase = retryable
                ? .transientRetry
                : .superseded
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: phase
            )
            if retryable {
                scheduleCodemapGraphIndexBuildRetry(
                    launchID: launchID,
                    authority: authority
                )
            }
            return
        }
        guard let engine = codemapSessionsByRootEpoch[authority.rootEpoch]?.engine else {
            finishCodemapGraphIndexBuildLaunch(
                launchID: launchID,
                authority: authority,
                phase: .superseded
            )
            return
        }

        updateCodemapGraphIndexBuildLaunchPhase(
            .engineScheduling,
            launchID: launchID,
            authority: authority
        )
        recordCodemapGraphIndexBuildStoreEvent(
            .engineScheduling,
            rootEpoch: authority.rootEpoch,
            phase: .engineScheduling
        )
        let disposition = await engine.scheduleGraphIndex(rootEpoch: authority.rootEpoch)
        guard codemapGraphIndexBuildLaunchIsCurrent(launchID: launchID, authority: authority) else {
            return
        }
        finishCodemapGraphIndexBuildLaunch(
            launchID: launchID,
            authority: authority,
            phase: disposition
        )
        if disposition == .handedOff {
            recordCodemapGraphIndexBuildStoreEvent(
                .handedOff,
                rootEpoch: authority.rootEpoch,
                phase: .handedOff
            )
        }
    }
}
