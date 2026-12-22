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
    func renderCodemapPresentation(
        _ bundle: WorkspaceCodemapFrozenPresentationBundle
    ) async throws -> WorkspaceCodemapPresentationRenderDisposition {
        try Task.checkCancellation()
        guard let session = codemapSessionsByRootEpoch[bundle.rootEpoch],
              let record = session.presentationRecordsByID[bundle.id]
        else {
            return .unavailable(.bundleNotRetained)
        }
        guard record.id == bundle.id,
              record.rootEpoch == bundle.rootEpoch,
              record.entries == bundle.entries,
              record.entries.count == record.handles.count
        else {
            return .unavailable(.bundleMetadataMismatch)
        }

        for (entry, handle) in zip(record.entries, record.handles) {
            guard codemapDemandIsCurrent(entry.ticket),
                  let demandRecord = codemapSessionsByRootEpoch[record.rootEpoch]?
                  .demandsByFileID[entry.ticket.fileID],
                  case let .ready(ready) = demandRecord.result,
                  codemapPresentationReadyMatches(
                      ready,
                      demandRecord: demandRecord,
                      entry: entry
                  )
            else {
                return .unavailable(.staleCurrentness(entry.ticket))
            }

            do {
                guard try handle.artifactKey() == entry.artifactKey,
                      try handle.outcome() == entry.outcome
                else {
                    return .unavailable(.staleCurrentness(entry.ticket))
                }
            } catch {
                return .unavailable(.handleRevoked(entry.ticket.fileID))
            }
        }

        let entries = record.entries
        let handles = record.handles
        let bundleID = bundle.id
        #if DEBUG
            let renderHook = codemapPresentationRenderHookForTesting
        #endif
        // Preserve caller priority for caller-awaited renders while executing off the store actor.
        let renderTask = Task.detached(priority: Task.currentPriority) { () throws -> WorkspaceCodemapPresentationRenderDisposition in
            var renderedEntries: [WorkspaceCodemapRenderedPresentationEntry] = []
            renderedEntries.reserveCapacity(entries.count)

            for (entry, handle) in zip(entries, handles) {
                try Task.checkCancellation()
                do {
                    guard try handle.artifactKey() == entry.artifactKey,
                          try handle.outcome() == entry.outcome
                    else {
                        return .unavailable(.staleCurrentness(entry.ticket))
                    }
                    guard let rendered = try handle.renderedCodemap(
                        displayPath: entry.logicalPath.displayPath
                    ) else {
                        return .unavailable(.noRenderableCodemap(entry.ticket.fileID))
                    }
                    renderedEntries.append(WorkspaceCodemapRenderedPresentationEntry(
                        ticket: entry.ticket,
                        logicalPath: entry.logicalPath,
                        artifactKey: entry.artifactKey,
                        outcome: entry.outcome,
                        text: rendered.text,
                        tokenCount: rendered.tokenCount
                    ))
                } catch {
                    return .unavailable(.handleRevoked(entry.ticket.fileID))
                }
            }
            #if DEBUG
                if let renderHook {
                    await renderHook(bundleID)
                }
            #endif
            return .ready(renderedEntries)
        }

        let renderedDisposition = try await withTaskCancellationHandler {
            try await renderTask.value
        } onCancel: {
            renderTask.cancel()
        }
        try Task.checkCancellation()

        guard case let .ready(renderedEntries) = renderedDisposition else {
            return renderedDisposition
        }

        guard let currentSession = codemapSessionsByRootEpoch[bundle.rootEpoch],
              let currentRecord = currentSession.presentationRecordsByID[bundle.id],
              currentRecord.id == bundle.id,
              currentRecord.rootEpoch == bundle.rootEpoch,
              currentRecord.entries == bundle.entries,
              currentRecord.entries.count == currentRecord.handles.count
        else {
            return .unavailable(.bundleNotRetained)
        }

        for (entry, handle) in zip(currentRecord.entries, currentRecord.handles) {
            guard codemapDemandIsCurrent(entry.ticket),
                  let demandRecord = codemapSessionsByRootEpoch[currentRecord.rootEpoch]?
                  .demandsByFileID[entry.ticket.fileID],
                  case let .ready(ready) = demandRecord.result,
                  codemapPresentationReadyMatches(
                      ready,
                      demandRecord: demandRecord,
                      entry: entry
                  )
            else {
                return .unavailable(.staleCurrentness(entry.ticket))
            }
            do {
                guard try handle.artifactKey() == entry.artifactKey,
                      try handle.outcome() == entry.outcome
                else {
                    return .unavailable(.staleCurrentness(entry.ticket))
                }
            } catch {
                return .unavailable(.handleRevoked(entry.ticket.fileID))
            }
        }

        return .ready(renderedEntries)
    }

    func revalidateCodemapOperationPresentationForPublication(
        _ receipt: WorkspaceCodemapOperationPresentationPublicationReceipt,
        rootScope: WorkspaceLookupRootScope
    ) async -> WorkspaceCodemapOperationPublicationDisposition {
        guard receipt.rootScope == rootScope else { return .stale(.rootScope) }
        let allowedRootIDs = Set(rootsForPathLookup(scope: rootScope).map(\.id))

        if receipt.completeRootSet {
            guard allowedRootIDs == Set(receipt.completeRootCatalogs.map(\.rootEpoch.rootID)) else {
                return .stale(.rootScope)
            }
            for catalog in receipt.completeRootCatalogs {
                guard let state = rootStatesByID[catalog.rootEpoch.rootID],
                      state.lifetimeID == catalog.rootEpoch.rootLifetimeID
                else { return .stale(.rootEpoch(catalog.rootEpoch)) }
                guard catalogGenerationsByRootID[catalog.rootEpoch.rootID] == catalog.catalogGeneration else {
                    return .stale(.rootEpoch(catalog.rootEpoch))
                }
                let currentSupportedFileIDs = state.fileIDsByRelativePath.values.filter { fileID in
                    guard isDiscoverableFileID(fileID), let file = filesByID[fileID] else { return false }
                    return SyntaxManager.supportsCodeMap(
                        fileExtension: (file.name as NSString).pathExtension
                    )
                }.sorted { $0.uuidString < $1.uuidString }
                guard currentSupportedFileIDs == catalog.supportedFileIDs else {
                    return .stale(.rootEpoch(catalog.rootEpoch))
                }
            }
        }

        for candidate in receipt.candidates {
            let rootEpoch = candidate.rootEpoch
            guard allowedRootIDs.contains(rootEpoch.rootID),
                  let state = rootStatesByID[rootEpoch.rootID],
                  state.lifetimeID == rootEpoch.rootLifetimeID
            else { return .stale(.rootEpoch(rootEpoch)) }
            guard catalogGenerationsByRootID[rootEpoch.rootID] == candidate.catalogGeneration,
                  let file = filesByID[candidate.fileID],
                  file.rootID == rootEpoch.rootID,
                  isDiscoverableFileID(candidate.fileID),
                  state.fileIDsByRelativePath[file.standardizedRelativePath] == candidate.fileID,
                  candidate.logicalPath.rootDisplayName == (
                      receipt.logicalRootDisplayNamesByRootID[rootEpoch.rootID] ?? state.root.name
                  ),
                  candidate.logicalPath.standardizedRelativePath == file.standardizedRelativePath
            else { return .stale(.catalog(fileID: candidate.fileID)) }
        }

        for ticket in receipt.demandTickets {
            guard allowedRootIDs.contains(ticket.rootEpoch.rootID),
                  codemapDemandIsCurrent(ticket),
                  let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
                  .demandsByFileID[ticket.fileID],
                  codemapTicketsShareDemand(record.ticket, ticket),
                  record.retainIDs.contains(ticket.retainID),
                  case let .ready(ready) = record.result,
                  codemapTicketsShareDemand(ready.ticket, ticket)
            else { return .stale(.demand(ticket)) }
        }

        for bundle in receipt.bundles {
            guard let record = codemapSessionsByRootEpoch[bundle.rootEpoch]?
                .presentationRecordsByID[bundle.bundleID],
                record.id == bundle.bundleID,
                record.rootEpoch == bundle.rootEpoch,
                record.entries.count == record.handles.count
            else {
                return .stale(.bundle(
                    rootEpoch: bundle.rootEpoch,
                    bundleID: bundle.bundleID
                ))
            }
            let retainedEntriesByFileID = Dictionary(
                uniqueKeysWithValues: zip(record.entries, record.handles).map { entry, handle in
                    (entry.ticket.fileID, (entry, handle))
                }
            )
            for entry in bundle.entries {
                guard let (retainedEntry, handle) = retainedEntriesByFileID[entry.ticket.fileID],
                      retainedEntry == entry
                else {
                    return .stale(.bundle(
                        rootEpoch: bundle.rootEpoch,
                        bundleID: bundle.bundleID
                    ))
                }
                guard let demandRecord = codemapSessionsByRootEpoch[bundle.rootEpoch]?
                    .demandsByFileID[entry.ticket.fileID],
                    demandRecord.retainIDs.contains(entry.ticket.retainID),
                    case let .ready(ready) = demandRecord.result,
                    codemapPresentationReadyMatches(
                        ready,
                        demandRecord: demandRecord,
                        entry: entry
                    )
                else {
                    return .stale(.bundle(
                        rootEpoch: bundle.rootEpoch,
                        bundleID: bundle.bundleID
                    ))
                }
                do {
                    guard try handle.artifactKey() == entry.artifactKey,
                          try handle.outcome() == entry.outcome
                    else {
                        return .stale(.bundle(
                            rootEpoch: bundle.rootEpoch,
                            bundleID: bundle.bundleID
                        ))
                    }
                } catch {
                    return .stale(.bundle(
                        rootEpoch: bundle.rootEpoch,
                        bundleID: bundle.bundleID
                    ))
                }
            }
        }

        if let automaticReceipt = receipt.automaticReceipt {
            let revalidation = await revalidateAutomaticCodemapSelection(
                automaticReceipt,
                rootScope: rootScope
            )
            guard revalidation.validTargets.count == automaticReceipt.roots.flatMap(\.targets).count else {
                return .stale(.automatic(revalidation.issues))
            }
        }
        return .current
    }

    func releaseCodemapPresentation(
        _ bundle: WorkspaceCodemapFrozenPresentationBundle
    ) -> Bool {
        guard var session = codemapSessionsByRootEpoch[bundle.rootEpoch],
              let record = session.presentationRecordsByID[bundle.id],
              record.rootEpoch == bundle.rootEpoch,
              record.entries == bundle.entries
        else {
            return false
        }
        session.presentationRecordsByID.removeValue(forKey: bundle.id)
        codemapSessionsByRootEpoch[bundle.rootEpoch] = session
        return true
    }

    func releaseReadyCodemapArtifactDemandRetain(
        _ ticket: WorkspaceCodemapArtifactDemandTicket,
        deadline: ContinuousClock.Instant? = nil
    ) async -> Bool {
        guard codemapDemandIsCurrent(ticket),
              let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
              .demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket),
              case .ready = record.result
        else { return false }
        return await cancelCodemapArtifactDemand(ticket, deadline: deadline)
    }

    func codemapDeadlineIsCurrent(_ deadline: ContinuousClock.Instant?) -> Bool {
        !Task.isCancelled && deadline.map { ContinuousClock.now < $0 } != false
    }

    func waitForCodemapSharedTask(
        _ task: Task<Void, Never>,
        deadline: ContinuousClock.Instant?
    ) async -> Bool {
        guard codemapDeadlineIsCurrent(deadline) else { return false }
        guard let deadline else {
            await task.value
            return !Task.isCancelled
        }
        let completed = await withCheckedContinuation { continuation in
            let race = CodemapSharedTaskDeadlineRace(continuation)
            Task {
                await task.value
                race.resolve(ContinuousClock.now < deadline)
            }
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                race.resolve(false)
            }
        }
        return completed && codemapDeadlineIsCurrent(deadline)
    }

    func cancelCodemapArtifactDemand(
        _ ticket: WorkspaceCodemapArtifactDemandTicket,
        deadline: ContinuousClock.Instant? = nil
    ) async -> Bool {
        guard codemapDemandIsCurrent(ticket),
              var session = codemapSessionsByRootEpoch[ticket.rootEpoch],
              var record = session.demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket),
              record.retainIDs.remove(ticket.retainID) != nil
        else {
            return false
        }
        if !record.retainIDs.isEmpty {
            session.demandsByFileID[ticket.fileID] = record
            codemapSessionsByRootEpoch[ticket.rootEpoch] = session
            return true
        }
        if case .unavailable(.cancelled) = record.result {
            return true
        }
        let shouldRevokeReadyArtifact = if case .ready = record.result {
            true
        } else {
            false
        }

        record.task?.cancel()
        let presentationIDs = session.presentationRecordsByID.compactMap { id, presentation in
            presentation.requestIDs.contains(ticket.requestID) ? id : nil
        }
        for id in presentationIDs {
            session.presentationRecordsByID.removeValue(forKey: id)
        }
        let retainedBundle = session.bundlesByRequestID.removeValue(forKey: ticket.requestID)
        record.result = .unavailable(.cancelled)
        record.task = nil
        session.demandsByFileID[ticket.fileID] = record
        codemapSessionsByRootEpoch[ticket.rootEpoch] = session
        retainedBundle?.close()
        let cleanupTask = Task(priority: .utility) { [weak self] in
            await self?.finishCancelledCodemapArtifactDemand(
                ticket,
                record: record,
                engine: session.engine,
                shouldRevokeReadyArtifact: shouldRevokeReadyArtifact
            )
            return ()
        }
        _ = await waitForCodemapSharedTask(cleanupTask, deadline: deadline)
        return true
    }

    func finishCancelledCodemapArtifactDemand(
        _ ticket: WorkspaceCodemapArtifactDemandTicket,
        record: CodemapDemandRecord,
        engine: WorkspaceCodemapBindingEngine?,
        shouldRevokeReadyArtifact: Bool
    ) async {
        if let engine {
            await codemapCancellationCleanupHook(ticket)
            _ = await engine.cancel(owner: record.owner)
            if shouldRevokeReadyArtifact {
                _ = await engine.revokeReadyArtifact(
                    rootEpoch: ticket.rootEpoch,
                    fileID: ticket.fileID,
                    requestGeneration: ticket.requestGeneration
                )
            }
        }
        if var currentSession = codemapSessionsByRootEpoch[ticket.rootEpoch],
           let currentRecord = currentSession.demandsByFileID[ticket.fileID],
           codemapTicketsShareDemand(currentRecord.ticket, ticket),
           currentRecord.retainIDs.isEmpty,
           case .unavailable(.cancelled) = currentRecord.result
        {
            currentSession.demandsByFileID.removeValue(forKey: ticket.fileID)
            codemapSessionsByRootEpoch[ticket.rootEpoch] = currentSession
        }
    }

    #if DEBUG
        struct CodemapPresentationOperationCounts: Equatable {
            let selectedMetadataResolutionRequests: Int
            let presentationCandidateRequests: Int
            let artifactDemandRequests: Int
            let presentationFreezeRequests: Int
            let setupTasksCreated: Int
            let demandTasksCreated: Int
            let targetedReadyFreezes: Int
            let fullRootGraphFreezes: Int
        }

        func setCodemapPathInvalidationStageHandlerForTesting(
            _ handler: (@Sendable (WorkspaceCodemapRootEpoch, UUID, CodemapPathInvalidationStage) async -> Void)?
        ) {
            codemapPathInvalidationStageHandlerForTesting = handler
        }

        func setCodemapPresentationRenderHookForTesting(
            _ handler: (@Sendable (WorkspaceCodemapFrozenPresentationBundleID) async -> Void)?
        ) {
            codemapPresentationRenderHookForTesting = handler
        }

        func codemapPathQuiescenceWaiterCountForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> Int {
            codemapPathQuiescenceWaitersByRootEpoch[rootEpoch]?.count ?? 0
        }

        func codemapPathFenceCountForTesting(rootID: UUID, relativePath: String) -> Int {
            let path = StandardizedPath.relative(relativePath)
            return codemapPathFenceTokensByID.values.count { token in
                token.rootEpoch.rootID == rootID && token.standardizedRelativePaths.contains(path)
            }
        }

        func discardedCodemapPathFenceReleaseCountForTesting() -> Int {
            discardedCodemapPathFenceReleaseCounterForTesting
        }

        func pendingCodemapGraphIndexRescheduleCountForTesting() -> Int {
            codemapGraphIndexBuildReschedulePendingRootEpochs.count
        }

        func revokeReadyCodemapArtifactContributionForTesting(
            _ ticket: WorkspaceCodemapArtifactDemandTicket
        ) async -> Bool {
            guard codemapDemandIsCurrent(ticket),
                  let engine = codemapSessionsByRootEpoch[ticket.rootEpoch]?.engine
            else { return false }
            return await engine.revokeReadyArtifact(
                rootEpoch: ticket.rootEpoch,
                fileID: ticket.fileID,
                requestGeneration: ticket.requestGeneration
            )
        }

        func codemapPresentationOperationCountsForTesting() -> CodemapPresentationOperationCounts {
            CodemapPresentationOperationCounts(
                selectedMetadataResolutionRequests: codeStructureSelectedMetadataResolutionRequestCountForTesting,
                presentationCandidateRequests: codemapPresentationCandidateRequestCountForTesting,
                artifactDemandRequests: codemapArtifactDemandRequestCountForTesting,
                presentationFreezeRequests: codemapPresentationFreezeRequestCountForTesting,
                setupTasksCreated: codemapSetupTaskCreationCountForTesting,
                demandTasksCreated: codemapDemandTaskCreationCountForTesting,
                targetedReadyFreezes: codemapTargetedReadyFreezeCountForTesting,
                fullRootGraphFreezes: codemapFullRootGraphFreezeCountForTesting
            )
        }

        func resetFilesInRootRequestCountForTesting() {
            filesInRootRequestCountForTesting = 0
        }

        func fileEnumerationRequestCountForTesting() -> Int {
            filesInRootRequestCountForTesting
        }

        func resetFileTreeFolderSnapshotVisitCountForTesting() {
            fileTreeFolderSnapshotVisitCountForTesting = 0
        }

        func fileTreeFolderSnapshotVisitCountValueForTesting() -> Int {
            fileTreeFolderSnapshotVisitCountForTesting
        }

        func resetAppliedIndexRecordLookupDiagnosticsForTesting() {
            appliedIndexRecordLookupRequestCountForTesting = 0
            appliedIndexRecordLookupRequestedRecordCountForTesting = 0
            appliedIndexRootSnapshotRequestCountForTesting = 0
        }

        func appliedIndexRecordLookupDiagnosticsForTesting() -> (
            lookupRequests: Int,
            requestedRecords: Int,
            rootSnapshots: Int
        ) {
            (
                lookupRequests: appliedIndexRecordLookupRequestCountForTesting,
                requestedRecords: appliedIndexRecordLookupRequestedRecordCountForTesting,
                rootSnapshots: appliedIndexRootSnapshotRequestCountForTesting
            )
        }

        func codemapArtifactDemandRetainCountForTesting(
            _ ticket: WorkspaceCodemapArtifactDemandTicket
        ) -> Int {
            guard let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
                .demandsByFileID[ticket.fileID],
                codemapTicketsShareDemand(record.ticket, ticket)
            else { return 0 }
            return record.retainIDs.count
        }

        func codemapArtifactDemandWaiterCountForTesting(
            _ ticket: WorkspaceCodemapArtifactDemandTicket
        ) -> Int {
            guard let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
                .demandsByFileID[ticket.fileID],
                codemapTicketsShareDemand(record.ticket, ticket)
            else { return 0 }
            return record.completion.waiterCount
        }

        func waitForCodemapArtifactDemandCompletionForTesting(
            _ ticket: WorkspaceCodemapArtifactDemandTicket
        ) async -> WorkspaceCodemapArtifactDemandResult {
            guard codemapDemandIsCurrent(ticket),
                  let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
                  .demandsByFileID[ticket.fileID],
                  codemapTicketsShareDemand(record.ticket, ticket),
                  record.retainIDs.contains(ticket.retainID)
            else {
                return .unavailable(.staleCurrentness)
            }
            let current = codemapDemandResult(record.result, for: ticket)
            guard case .pending = current, record.task != nil else {
                return current
            }
            await record.completion.wait()
            return codemapArtifactDemandStatus(ticket)
        }

        func codemapArtifactDemandRetainCountForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            fileID: UUID
        ) -> Int {
            codemapSessionsByRootEpoch[rootEpoch]?.demandsByFileID[fileID]?.retainIDs.count ?? 0
        }

        struct CodemapArtifactDemandCleanupSnapshot: Equatable {
            let demandRecordPresent: Bool
            let bundlePresent: Bool
            let ownerCount: Int
            let liveOverlayPresent: Bool
        }

        func codemapArtifactDemandCleanupSnapshotForTesting(
            _ ticket: WorkspaceCodemapArtifactDemandTicket
        ) async -> CodemapArtifactDemandCleanupSnapshot {
            let session = codemapSessionsByRootEpoch[ticket.rootEpoch]
            let demandRecordPresent = session?.demandsByFileID[ticket.fileID] != nil
            let bundlePresent = session?.bundlesByRequestID[ticket.requestID] != nil
            let engine = session?.engine
            let ownerCount = await engine?.accounting().ownerCount ?? 0
            let liveBundle = await engine?.freezeReadyArtifact(
                rootEpoch: ticket.rootEpoch,
                fileID: ticket.fileID,
                requestGeneration: ticket.requestGeneration
            )
            let liveOverlayPresent = liveBundle != nil
            liveBundle?.close()
            return CodemapArtifactDemandCleanupSnapshot(
                demandRecordPresent: demandRecordPresent,
                bundlePresent: bundlePresent,
                ownerCount: ownerCount,
                liveOverlayPresent: liveOverlayPresent
            )
        }

        func codemapPresentationRetainCountForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> Int {
            codemapSessionsByRootEpoch[rootEpoch]?.presentationRecordsByID.count ?? 0
        }
    #endif

    func performCodemapSetup(
        authority: CodemapRootAuthority,
        evidence: WorkspaceCodemapRootEligibilityEvidence?
    ) async -> CodemapSetupDisposition {
        guard codemapAuthorityIsCurrent(authority) else {
            return .unavailable(.staleCurrentness)
        }

        let runtime: CodeMapArtifactRuntime
        let runtimeProvider = codemapRuntimeProvider
        do {
            // CodeMapArtifactRuntime initialization performs synchronous filesystem/flock setup.
            // Run it off the WorkspaceFileContextStore actor and off Swift's cooperative pool so
            // root catalog hydration and sidebar/session restoration can never stall on it.
            runtime = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let resolved = try runtimeProvider()
                        continuation.resume(returning: resolved)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            let disposition = CodemapSetupDisposition.unavailable(.runtimeFailure)
            publishCodemapSetupDisposition(disposition, authority: authority)
            return disposition
        }
        guard codemapAuthorityIsCurrent(authority), !Task.isCancelled else {
            return .unavailable(.staleCurrentness)
        }

        let endpoint = WorkspaceCodemapBindingIntegrationEndpoint(
            sourceReader: WorkspaceCodemapValidatedSourceReaderClient { [weak self] identity, fingerprint, maximumBytes, ownerID in
                guard let self else {
                    throw WorkspaceCodemapBindingIntegrationRoutingError.routeDetached(
                        WorkspaceCodemapRootEpoch(
                            rootID: identity.rootID,
                            rootLifetimeID: identity.rootLifetimeID
                        )
                    )
                }
                return try await readCodemapSource(
                    identity: identity,
                    expectedFingerprint: fingerprint,
                    maximumBytes: maximumBytes,
                    ownerID: ownerID,
                    authority: authority
                )
            },
            catalogClient: WorkspaceCodemapBindingCatalogClient { [weak self] rootEpoch, relativePath in
                guard let self else { return nil }
                return await codemapManifestCandidate(
                    rootEpoch: rootEpoch,
                    relativePath: relativePath,
                    authority: authority
                )
            } readGraphIndexCatalogPage: { [weak self] request in
                guard let self else { return .unavailable(.rootNotCurrent) }
                return await readCodemapGraphIndexCatalogPage(
                    request,
                    authority: authority
                )
            } revalidateGraphIndexCatalogToken: { [weak self] rootEpoch, token in
                guard let self else { return .unavailable(.rootNotCurrent) }
                return await revalidateCodemapGraphIndexCatalogToken(
                    rootEpoch: rootEpoch,
                    token: token,
                    authority: authority
                )
            } publishMarkerReadiness: { [weak self] update in
                guard let self else { return false }
                return await acceptCodemapMarkerReadinessUpdate(
                    update,
                    authority: authority
                )
            } reportRootAuthorityInvalidated: { [weak self] registration in
                await self?.acceptCodemapRootAuthorityInvalidation(
                    registration: registration,
                    authority: authority
                )
            }
        )
        let registry = runtime.bindingIntegrationRegistry
        guard let routeToken = await registry.register(
            rootEpoch: authority.rootEpoch,
            endpoint: endpoint
        ) else {
            let disposition = CodemapSetupDisposition.unavailable(.routeConflict)
            publishCodemapSetupDisposition(disposition, authority: authority)
            return disposition
        }
        guard codemapAuthorityIsCurrent(authority), !Task.isCancelled else {
            _ = await registry.unregister(routeToken)
            return .unavailable(.staleCurrentness)
        }

        codemapSessionsByRootEpoch[authority.rootEpoch]?.endpoint = endpoint
        codemapSessionsByRootEpoch[authority.rootEpoch]?.routeToken = routeToken
        codemapSessionsByRootEpoch[authority.rootEpoch]?.runtime = runtime

        let engine: WorkspaceCodemapBindingEngine
        do {
            engine = try runtime.bindingEngine()
        } catch {
            _ = await registry.unregister(routeToken)
            if codemapAuthorityIsCurrent(authority) {
                codemapSessionsByRootEpoch[authority.rootEpoch]?.endpoint = nil
                codemapSessionsByRootEpoch[authority.rootEpoch]?.routeToken = nil
                codemapSessionsByRootEpoch[authority.rootEpoch]?.runtime = nil
            }
            let disposition = CodemapSetupDisposition.unavailable(.runtimeFailure)
            publishCodemapSetupDisposition(disposition, authority: authority)
            return disposition
        }
        guard codemapAuthorityIsCurrent(authority), !Task.isCancelled else {
            _ = await registry.unregister(routeToken)
            await fenceLateCodemapSetup(engine: engine, authority: authority)
            return .unavailable(.staleCurrentness)
        }
        codemapSessionsByRootEpoch[authority.rootEpoch]?.engine = engine
        if codemapSessionsByRootEpoch[authority.rootEpoch]?.engine != nil {
            // The live session is now this epoch's engine owner, so an earlier detach's retained
            // release would be a second owner of one obligation — and the epoch it names is the
            // one being registered here, not a retired binding.
            codemapRetainedTerminalReleasesByRootEpoch.removeValue(forKey: authority.rootEpoch)
        }

        let registration = codemapSetupRegistration(for: authority)
        let rootSelectionGraph = selectionGraphFactory.make(rootEpoch: authority.rootEpoch)
        let registrationResult = await engine.registerRoot(
            registration,
            evidence: evidence,
            selectionGraph: rootSelectionGraph
        )
        guard codemapAuthorityIsCurrent(authority), !Task.isCancelled else {
            _ = await registry.unregister(routeToken)
            await fenceLateCodemapSetup(engine: engine, authority: authority)
            return .unavailable(.staleCurrentness)
        }

        let disposition: CodemapSetupDisposition = switch registrationResult {
        case .registered, .exactDuplicate:
            .ready
        case let .unavailable(state):
            switch state {
            case let .terminalUnavailable(reason):
                .unavailable(.rootTerminal(reason))
            case let .transientUnavailable(reason, _):
                .unavailable(.rootTransient(reason))
            case .unresolved, .resolving, .eligible:
                .unavailable(.registrationFailed)
            }
        case .busy:
            .unavailable(.busy(retryAfterMilliseconds: nil))
        case .failed:
            .unavailable(.registrationFailed)
        }
        publishCodemapSetupDisposition(disposition, authority: authority)
        if case .ready = disposition {
            if let graph = await engine.selectionGraph(rootEpoch: authority.rootEpoch),
               graph === rootSelectionGraph,
               var session = codemapSessionsByRootEpoch[authority.rootEpoch],
               session.authority == authority,
               session.engine === engine
            {
                session.selectionGraph = graph
                codemapSessionsByRootEpoch[authority.rootEpoch] = session
            }
            startCodemapGraphStatusObserver(authority: authority, engine: engine)
            // A demand can complete the setup that a stopped launch gave up on. Nothing else would
            // rebuild the graph until the slow timer fired, so start it from the ready session now.
            if codemapGraphIndexRetryExhaustionByRootEpoch[authority.rootEpoch] != nil {
                if codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch]?.phase == .retryExhausted {
                    codemapGraphIndexBuildLaunchesByRootEpoch.removeValue(forKey: authority.rootEpoch)
                }
                scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: authority.rootEpoch)
            }
        }
        return disposition
    }

    func startCodemapGraphStatusObserver(
        authority: CodemapRootAuthority,
        engine: WorkspaceCodemapBindingEngine
    ) {
        guard var session = codemapSessionsByRootEpoch[authority.rootEpoch],
              session.authority == authority,
              session.engine === engine
        else { return }
        session.graphStatusTask?.cancel()
        session.graphExecutionStatusTask?.cancel()
        let task = Task(priority: .utility) { [weak self] in
            guard let graph = await engine.selectionGraph(rootEpoch: authority.rootEpoch) else { return }
            let stream = await graph.statusUpdates()
            for await accounting in stream {
                guard !Task.isCancelled else { return }
                await self?.acceptCodemapGraphStatus(
                    accounting,
                    authority: authority,
                    engine: engine,
                    graph: graph
                )
            }
        }
        session.graphStatusTask = task
        session.graphExecutionStatusTask = Task(priority: .utility) { [weak self] in
            let stream = await engine.graphIndexExecutionUpdates(rootEpoch: authority.rootEpoch)
            for await report in stream {
                guard !Task.isCancelled else { return }
                await self?.acceptCodemapGraphIndexExecutionReport(
                    report,
                    authority: authority,
                    engine: engine
                )
            }
        }
        codemapSessionsByRootEpoch[authority.rootEpoch] = session
    }

    func acceptCodemapGraphStatus(
        _ accounting: WorkspaceCodemapGraphIncrementalAccounting,
        authority: CodemapRootAuthority,
        engine: WorkspaceCodemapBindingEngine,
        graph: WorkspaceCodemapSelectionGraph
    ) {
        guard let session = codemapSessionsByRootEpoch[authority.rootEpoch],
              session.authority == authority,
              session.engine === engine,
              session.selectionGraph === graph,
              codemapAuthorityIsCurrent(authority)
        else { return }
        codemapGraphAccountingByRootEpoch[authority.rootEpoch] = accounting
        publishCodemapRootStatusesIfChanged()
    }

    func acceptCodemapGraphIndexExecutionReport(
        _ report: WorkspaceCodemapGraphIndexExecutionReport,
        authority: CodemapRootAuthority,
        engine: WorkspaceCodemapBindingEngine
    ) {
        guard let session = codemapSessionsByRootEpoch[authority.rootEpoch],
              session.authority == authority,
              session.engine === engine,
              codemapAuthorityIsCurrent(authority)
        else { return }
        let previous = codemapGraphIndexExecutionStatesByRootEpoch.updateValue(report, forKey: authority.rootEpoch)
        if previous != report {
            publishCodemapRootStatusesIfChanged()
        }
    }

    func performCodemapDemand(
        ticket: WorkspaceCodemapArtifactDemandTicket,
        priority: CodeMapArtifactBuildPriority
    ) async {
        guard codemapDemandIsCurrent(ticket),
              let session = codemapSessionsByRootEpoch[ticket.rootEpoch],
              let record = session.demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket)
        else { return }

        let setupDisposition: CodemapSetupDisposition = if let existing = session.setupDisposition {
            existing
        } else if let setupTask = session.setupTask {
            await setupTask.value
        } else {
            .unavailable(.runtimeFailure)
        }

        guard codemapDemandIsCurrent(ticket), !Task.isCancelled,
              let refreshedSession = codemapSessionsByRootEpoch[ticket.rootEpoch],
              let refreshedRecord = refreshedSession.demandsByFileID[ticket.fileID],
              refreshedRecord.ticket == ticket
        else { return }

        switch setupDisposition {
        case let .unavailable(reason):
            publishCodemapDemandResult(.unavailable(reason), ticket: ticket)
            return
        case .ready:
            break
        }
        guard let engine = refreshedSession.engine else {
            publishCodemapDemandResult(.unavailable(.runtimeFailure), ticket: ticket)
            return
        }

        let engineResult = await engine.demand(WorkspaceCodemapBindingDemand(
            owner: refreshedRecord.owner,
            identity: refreshedRecord.identity,
            requestGeneration: ticket.requestGeneration,
            catalogGeneration: ticket.catalogGeneration,
            pathGeneration: ticket.pathGeneration,
            ingressGeneration: ticket.ingressGeneration,
            priority: priority,
            language: refreshedRecord.language
        ))
        let result = await codemapDemandResultHook(ticket, engineResult)
        guard codemapDemandIsCurrent(ticket), !Task.isCancelled else { return }

        switch result {
        case let .ready(snapshot), let .alreadyReady(snapshot):
            await publishCodemapReady(
                snapshot: snapshot,
                engine: engine,
                ticket: ticket
            )
        case let .unavailable(reason):
            publishCodemapDemandResult(
                .unavailable(.demandUnavailable(reason)),
                ticket: ticket
            )
        case let .busy(retryAfterMilliseconds):
            publishCodemapDemandResult(
                .unavailable(.busy(retryAfterMilliseconds: retryAfterMilliseconds)),
                ticket: ticket
            )
        case .rejected(.staleCompletion):
            publishCodemapDemandResult(.unavailable(.staleCurrentness), ticket: ticket)
        case let .rejected(rejection):
            publishCodemapDemandResult(
                .unavailable(.rejected(rejection)),
                ticket: ticket
            )
        case .cancelled:
            publishCodemapDemandResult(.unavailable(.cancelled), ticket: ticket)
        }
    }

    func publishCodemapReady(
        snapshot: WorkspaceCodemapLiveReadySnapshot,
        engine: WorkspaceCodemapBindingEngine,
        ticket: WorkspaceCodemapArtifactDemandTicket
    ) async {
        guard codemapDemandIsCurrent(ticket),
              let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
              .demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket)
        else { return }

        await codemapReadyPublicationHook(ticket)
        #if DEBUG
            codemapTargetedReadyFreezeCountForTesting += 1
        #endif
        guard let bundle = await engine.freezeReadyArtifact(
            rootEpoch: ticket.rootEpoch,
            fileID: ticket.fileID,
            requestGeneration: ticket.requestGeneration
        ) else {
            publishCodemapDemandResult(.unavailable(.staleCurrentness), ticket: ticket)
            return
        }
        guard codemapDemandIsCurrent(ticket),
              bundle.rootEpoch == ticket.rootEpoch,
              bundle.catalogGeneration == ticket.catalogGeneration,
              snapshot.rootEpoch == ticket.rootEpoch,
              snapshot.fileID == ticket.fileID,
              snapshot.standardizedRelativePath == record.identity.standardizedRelativePath,
              snapshot.requestGeneration == ticket.requestGeneration,
              let frozenSnapshot = try? bundle.snapshot().first(where: {
                  $0.fileID == ticket.fileID &&
                      $0.standardizedRelativePath == record.identity.standardizedRelativePath &&
                      $0.requestGeneration == ticket.requestGeneration &&
                      $0.artifactKey == snapshot.artifactKey
              }),
              frozenSnapshot == snapshot,
              let handle = try? bundle.handle(for: ticket.fileID),
              (try? handle.artifactKey()) == snapshot.artifactKey
        else {
            bundle.close()
            if codemapDemandIsCurrent(ticket) {
                publishCodemapDemandResult(.unavailable(.staleCurrentness), ticket: ticket)
            }
            return
        }

        guard var session = codemapSessionsByRootEpoch[ticket.rootEpoch],
              session.demandsByFileID[ticket.fileID]?.ticket == ticket
        else {
            bundle.close()
            return
        }
        session.bundlesByRequestID[ticket.requestID] = bundle
        codemapSessionsByRootEpoch[ticket.rootEpoch] = session

        let ready = WorkspaceCodemapArtifactDemandReady(
            ticket: ticket,
            identity: record.identity,
            snapshot: snapshot,
            handle: handle
        )
        guard publishCodemapDemandResult(.ready(ready), ticket: ticket) else {
            codemapSessionsByRootEpoch[ticket.rootEpoch]?
                .bundlesByRequestID.removeValue(forKey: ticket.requestID)
            bundle.close()
            return
        }
    }

    func fenceLateCodemapSetup(
        engine: WorkspaceCodemapBindingEngine,
        authority: CodemapRootAuthority
    ) async {
        if codemapAuthorityMatchesLoadedRoot(authority) {
            _ = await engine.invalidateRepositoryAuthority(rootEpoch: authority.rootEpoch)
        } else {
            await engine.unloadRoot(rootEpoch: authority.rootEpoch)
        }
    }

    func publishCodemapSetupDisposition(
        _ disposition: CodemapSetupDisposition,
        authority: CodemapRootAuthority
    ) {
        guard codemapAuthorityIsCurrent(authority) else { return }
        codemapSessionsByRootEpoch[authority.rootEpoch]?.setupDisposition = disposition
        codemapSessionsByRootEpoch[authority.rootEpoch]?.setupTask = nil
    }

    @discardableResult
    func publishCodemapDemandResult(
        _ result: WorkspaceCodemapArtifactDemandResult,
        ticket: WorkspaceCodemapArtifactDemandTicket
    ) -> Bool {
        guard codemapDemandIsCurrent(ticket),
              var session = codemapSessionsByRootEpoch[ticket.rootEpoch],
              var record = session.demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket)
        else { return false }
        record.result = result
        record.task = nil
        session.demandsByFileID[ticket.fileID] = record
        codemapSessionsByRootEpoch[ticket.rootEpoch] = session
        return true
    }

    func codemapGraphIndexCatalogShardAndToken(
        authority: CodemapRootAuthority
    ) -> (shard: RootCatalogShard, token: WorkspaceCodemapGraphIndexCatalogToken)? {
        guard codemapAuthorityIsCurrent(authority),
              let state = rootStatesByID[authority.rootEpoch.rootID],
              state.lifetimeID == authority.rootEpoch.rootLifetimeID,
              state.root.standardizedFullPath == authority.standardizedRootPath,
              let shard = publishedRootCatalogShardsByRootID[authority.rootEpoch.rootID],
              shard.key.rootID == authority.rootEpoch.rootID,
              shard.key.lifetimeID == authority.rootEpoch.rootLifetimeID,
              shard.root.id == authority.rootEpoch.rootID,
              shard.root.standardizedFullPath == authority.standardizedRootPath,
              shard.key.canonicalConfigurationIdentity.canonicalPath == authority.standardizedRootPath,
              catalogGenerationsByRootID[authority.rootEpoch.rootID] != nil
        else { return nil }
        // File edits, moves, removals and authority changes advance the graph invalidation
        // generation before publication. Folder-only deltas and search-index promotions do
        // not. Keep the projection token across those changes, even after a shard rebuild.
        let epoch = authority.rootEpoch
        let invalidation = codemapGraphIndexInvalidationGenerationsByRootEpoch[epoch] ?? 1
        guard let session = codemapSessionsByRootEpoch[epoch], session.authority == authority else { return nil }
        if let token = session.graphCatalogToken, token.graphIndexInvalidationGeneration == invalidation {
            guard token.topologyGeneration <= shard.key.topologyGeneration,
                  token.appliedIndexGeneration <= shard.appliedIndexGeneration
            else { return nil }
            return (shard, token)
        }
        let token = WorkspaceCodemapGraphIndexCatalogToken(
            rootEpoch: epoch,
            topologyGeneration: shard.key.topologyGeneration,
            appliedIndexGeneration: shard.appliedIndexGeneration,
            catalogGeneration: authority.catalogGeneration,
            ingressGeneration: authority.ingressGeneration,
            graphIndexInvalidationGeneration: invalidation
        )
        codemapSessionsByRootEpoch[epoch]?.graphCatalogToken = token
        return (shard, token)
    }

    func advanceCodemapGraphIndexInvalidationGeneration(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        let current = codemapGraphIndexInvalidationGenerationsByRootEpoch[rootEpoch] ?? 1
        codemapGraphIndexInvalidationGenerationsByRootEpoch[rootEpoch] = current == .max
            ? 0
            : current + 1
    }

    func codemapGraphIndexCatalogIsFenced(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        codemapPathFenceTokensByID.values.contains { $0.rootEpoch == rootEpoch }
            || codemapRootMutationFenceTokensByRootEpoch[rootEpoch] != nil
            || codemapPathInvalidationFlightsByRootEpoch[rootEpoch] != nil
            || (codemapPathLocalCatalogMutationDepthByRootID[rootEpoch.rootID] ?? 0) > 0
    }

    func ensureCodemapGraphIndexCatalogShard(
        authority: CodemapRootAuthority
    ) async -> Bool {
        for _ in 0 ..< 2 {
            if codemapGraphIndexCatalogShardAndToken(authority: authority) != nil {
                return true
            }
            guard let flightKey = codemapGraphIndexCatalogShardFlightKey(authority: authority) else {
                return false
            }
            let waiterID = UUID()
            let buildTask: Task<RootCatalogShard?, Never>
            if var existing = inFlightCodemapGraphIndexCatalogShardBuilds[flightKey] {
                existing.waiterIDs.insert(waiterID)
                inFlightCodemapGraphIndexCatalogShardBuilds[flightKey] = existing
                buildTask = existing.task
            } else {
                guard let state = rootStatesByID[flightKey.rootEpoch.rootID] else { return false }
                #if DEBUG
                    let buildHandler = codemapGraphIndexCatalogBuildHandler
                    codemapGraphIndexCatalogBuildSnapshotCountForTesting += 1
                #endif
                // Only the flight leader needs to retain full-root records across the build.
                let snapshot = CodemapGraphIndexCatalogShardBuildSnapshot(
                    key: flightKey.key,
                    root: state.root,
                    appliedIndexGeneration: flightKey.appliedIndexGeneration,
                    files: state.fileIDsByRelativePath.values.compactMap { filesByID[$0] },
                    folders: state.folderIDsByRelativePath.values.compactMap { foldersByID[$0] },
                    managedOnlyFileIDs: managedOnlyFileIDs,
                    managedOnlyFolderIDs: managedOnlyFolderIDs
                )
                let createdTask = Task.detached(priority: .utility) { [snapshot] in
                    #if DEBUG
                        if let buildHandler {
                            await buildHandler(flightKey.rootEpoch)
                        }
                    #endif
                    guard !Task.isCancelled else { return nil as RootCatalogShard? }
                    guard let hostLease = try? await HostResourceBudget.shared.acquire(
                        .cpu,
                        background: true
                    ) else {
                        return nil
                    }
                    defer { hostLease.release() }
                    guard !Task.isCancelled else { return nil as RootCatalogShard? }
                    return Self.buildCodemapGraphIndexCatalogShard(snapshot: snapshot)
                }
                inFlightCodemapGraphIndexCatalogShardBuilds[flightKey] = CodemapGraphIndexCatalogShardFlight(
                    task: createdTask,
                    waiterIDs: [waiterID]
                )
                buildTask = createdTask
            }

            let shard = await withTaskCancellationHandler {
                await buildTask.value
            } onCancel: {
                Task { [weak self] in
                    await self?.releaseCodemapGraphIndexCatalogShardFlightWaiter(flightKey, waiterID: waiterID)
                }
            }
            releaseCodemapGraphIndexCatalogShardFlightWaiter(flightKey, waiterID: waiterID)
            guard !Task.isCancelled, let shard else { return false }
            switch publishCodemapGraphIndexCatalogShard(shard, authority: authority, flightKey: flightKey) {
            case .ready:
                return true
            case .retry:
                continue
            case .unavailable:
                return false
            }
        }
        return codemapGraphIndexCatalogShardAndToken(authority: authority) != nil
    }

    private func releaseCodemapGraphIndexCatalogShardFlightWaiter(
        _ flightKey: CodemapGraphIndexCatalogShardFlightKey,
        waiterID: UUID
    ) {
        guard var flight = inFlightCodemapGraphIndexCatalogShardBuilds[flightKey] else { return }
        guard flight.waiterIDs.remove(waiterID) != nil else { return }
        if flight.waiterIDs.isEmpty {
            inFlightCodemapGraphIndexCatalogShardBuilds.removeValue(forKey: flightKey)
            flight.task.cancel()
        } else {
            inFlightCodemapGraphIndexCatalogShardBuilds[flightKey] = flight
        }
    }

    private func codemapGraphIndexCatalogShardFlightKey(
        authority: CodemapRootAuthority
    ) -> CodemapGraphIndexCatalogShardFlightKey? {
        guard codemapAuthorityIsCurrent(authority),
              !codemapGraphIndexCatalogIsFenced(rootEpoch: authority.rootEpoch),
              let state = rootStatesByID[authority.rootEpoch.rootID],
              state.lifetimeID == authority.rootEpoch.rootLifetimeID,
              state.root.standardizedFullPath == authority.standardizedRootPath,
              let key = rootCatalogShardKey(for: state.root),
              let appliedIndexGeneration = appliedIndexGenerationsByRootID[authority.rootEpoch.rootID],
              canPublishAnotherRootCatalogShard(rootID: authority.rootEpoch.rootID)
        else { return nil }
        return CodemapGraphIndexCatalogShardFlightKey(
            rootEpoch: authority.rootEpoch,
            key: key,
            appliedIndexGeneration: appliedIndexGeneration,
            graphIndexInvalidationGeneration:
            codemapGraphIndexInvalidationGenerationsByRootEpoch[authority.rootEpoch] ?? 1
        )
    }

    nonisolated static func buildCodemapGraphIndexCatalogShard(
        snapshot: CodemapGraphIndexCatalogShardBuildSnapshot
    ) -> RootCatalogShard {
        let files = snapshot.files
            .filter { !snapshot.managedOnlyFileIDs.contains($0.id) }
            .sorted(by: searchRootCatalogFilePrecedes)
        let folders = snapshot.folders
            .filter { !snapshot.managedOnlyFolderIDs.contains($0.id) }
            .sorted(by: searchCatalogFolderPrecedes)
        let entries = files.map { WorkspaceSearchCatalogEntry(file: $0, root: snapshot.root) }
        let syntaxManager = SyntaxManager()
        let projectionFiles = files.compactMap { file -> RootCatalogProjectionFile? in
            let fileExtension = (file.name as NSString).pathExtension
            guard SyntaxManager.supportsCodeMap(fileExtension: fileExtension),
                  let language = syntaxManager.language(forFileExtension: fileExtension)
            else { return nil }
            return RootCatalogProjectionFile(file: file, language: language)
        }
        return RootCatalogShard(
            key: snapshot.key,
            root: snapshot.root,
            files: files,
            precomputedProjectionFiles: projectionFiles,
            folders: folders,
            entries: entries,
            pathSearchIndex: nil,
            appliedIndexGeneration: snapshot.appliedIndexGeneration
        )
    }

    private func publishCodemapGraphIndexCatalogShard(
        _ shard: RootCatalogShard,
        authority: CodemapRootAuthority,
        flightKey: CodemapGraphIndexCatalogShardFlightKey
    ) -> CodemapGraphIndexCatalogShardPublicationDisposition {
        if codemapGraphIndexCatalogShardAndToken(authority: authority) != nil {
            return .ready
        }
        let rootEpoch = authority.rootEpoch
        guard codemapAuthorityIsCurrent(authority),
              !codemapGraphIndexCatalogIsFenced(rootEpoch: rootEpoch),
              let state = rootStatesByID[rootEpoch.rootID],
              state.lifetimeID == rootEpoch.rootLifetimeID,
              state.root.standardizedFullPath == authority.standardizedRootPath,
              rootCatalogShardKey(for: state.root) == flightKey.key,
              appliedIndexGenerationsByRootID[rootEpoch.rootID] == flightKey.appliedIndexGeneration,
              (codemapGraphIndexInvalidationGenerationsByRootEpoch[rootEpoch] ?? 1)
              == flightKey.graphIndexInvalidationGeneration
        else {
            return codemapAuthorityIsCurrent(authority) ? .retry : .unavailable
        }
        guard canPublishAnotherRootCatalogShard(rootID: rootEpoch.rootID) else {
            return .unavailable
        }
        publishedRootCatalogShardsByRootID[rootEpoch.rootID] = shard
        rootCatalogShardDeltaStatesByRootID[rootEpoch.rootID] = RootCatalogShardDeltaState(
            lifetimeID: rootEpoch.rootLifetimeID,
            lastAppliedIndexGeneration: flightKey.appliedIndexGeneration,
            isDirty: false,
            capability: .recordsOnly
        )
        registerPublishedRootCatalogShard(shard, kind: .authoritative)
        publishCodemapRootStatusesIfChanged()
        return .ready
    }

    func readCodemapGraphIndexCatalogPage(
        _ request: WorkspaceCodemapGraphIndexCatalogPageRequest,
        authority: CodemapRootAuthority
    ) async -> WorkspaceCodemapGraphIndexCatalogPageDisposition {
        guard request.rootEpoch == authority.rootEpoch else { return .stale }
        guard request.cursor == nil || request.token != nil else { return .stale }
        guard codemapAuthorityIsCurrent(authority) else { return .stale }
        if codemapGraphIndexCatalogIsFenced(rootEpoch: authority.rootEpoch) {
            return request.token == nil ? .unavailable(.catalogNotReady) : .stale
        }
        guard await ensureCodemapGraphIndexCatalogShard(authority: authority) else {
            return codemapAuthorityIsCurrent(authority)
                ? .unavailable(.catalogNotReady)
                : .stale
        }
        guard let current = codemapGraphIndexCatalogShardAndToken(authority: authority) else {
            return .unavailable(.catalogNotReady)
        }
        guard request.token == nil || request.token == current.token else { return .stale }
        guard let session = codemapSessionsByRootEpoch[authority.rootEpoch],
              session.authority == authority
        else { return .stale }

        let startIndex: Int
        if let cursor = request.cursor {
            guard let cursorIndex = current.shard.projectionFileIndexByID[cursor.fileID],
                  current.shard.projectionFiles[cursorIndex].file.standardizedRelativePath
                  == cursor.standardizedRelativePath
            else { return .stale }
            startIndex = cursorIndex + 1
        } else {
            startIndex = 0
        }

        var entries: [WorkspaceCodemapGraphIndexCatalogCandidate] = []
        entries.reserveCapacity(min(
            request.maximumEntryCount,
            current.shard.projectionFiles.count - startIndex
        ))
        var pathByteCount: UInt64 = 0
        var nextIndex = startIndex
        while nextIndex < current.shard.projectionFiles.count,
              entries.count < request.maximumEntryCount
        {
            let projectionFile = current.shard.projectionFiles[nextIndex]
            let file = projectionFile.file
            guard let state = rootStatesByID[authority.rootEpoch.rootID],
                  state.lifetimeID == authority.rootEpoch.rootLifetimeID,
                  state.fileIDsByRelativePath[file.standardizedRelativePath] == file.id,
                  filesByID[file.id] == file,
                  isDiscoverableFileID(file.id),
                  let identity = WorkspaceCodemapArtifactBindingIdentity(
                      rootID: authority.rootEpoch.rootID,
                      rootLifetimeID: authority.rootEpoch.rootLifetimeID,
                      fileID: file.id,
                      standardizedRootPath: authority.standardizedRootPath,
                      standardizedRelativePath: file.standardizedRelativePath,
                      standardizedFullPath: file.standardizedFullPath
                  )
            else { return .stale }

            guard let candidatePathByteCount = UInt64(exactly: file.standardizedRelativePath.utf8.count),
                  candidatePathByteCount <= request.maximumPathByteCount
            else { return .unavailable(.catalogUnavailable) }
            let (nextPathByteCount, overflow) = pathByteCount.addingReportingOverflow(candidatePathByteCount)
            guard !overflow else { return .unavailable(.catalogUnavailable) }
            if nextPathByteCount > request.maximumPathByteCount {
                break
            }

            let pathGeneration = session.pathGenerationsByRelativePath[file.standardizedRelativePath]
                ?? authority.ingressGeneration
            entries.append(WorkspaceCodemapGraphIndexCatalogCandidate(
                identity: identity,
                language: projectionFile.language,
                requestGeneration: pathGeneration,
                pathGeneration: pathGeneration
            ))
            pathByteCount = nextPathByteCount
            nextIndex += 1
        }

        guard !entries.isEmpty || nextIndex == current.shard.projectionFiles.count else {
            return .unavailable(.catalogUnavailable)
        }
        let isEnd = nextIndex == current.shard.projectionFiles.count
        let nextCursor = isEnd ? nil : entries.last.map {
            WorkspaceCodemapGraphIndexCatalogCursor(
                standardizedRelativePath: $0.identity.standardizedRelativePath,
                fileID: $0.identity.fileID
            )
        }
        guard let supportedCandidateCountThroughPage = UInt64(exactly: nextIndex),
              let projectedSupportedCandidateTotal = UInt64(exactly: current.shard.projectionFiles.count)
        else {
            return .unavailable(.catalogUnavailable)
        }
        switch WorkspaceCodemapGraphIndexCatalogPage.validated(
            request: request,
            token: current.token,
            entries: entries,
            nextCursor: nextCursor,
            isEnd: isEnd,
            supportedCandidateCountThroughPage: supportedCandidateCountThroughPage,
            projectedSupportedCandidateTotal: projectedSupportedCandidateTotal
        ) {
        case let .success(page):
            return .page(page)
        case .failure:
            return .unavailable(.catalogUnavailable)
        }
    }

    func revalidateCodemapGraphIndexCatalogToken(
        rootEpoch: WorkspaceCodemapRootEpoch,
        token: WorkspaceCodemapGraphIndexCatalogToken,
        authority: CodemapRootAuthority
    ) async -> WorkspaceCodemapGraphIndexCatalogTokenDisposition {
        guard rootEpoch == authority.rootEpoch, token.rootEpoch == rootEpoch,
              codemapAuthorityIsCurrent(authority), !codemapGraphIndexCatalogIsFenced(rootEpoch: rootEpoch)
        else { return .stale }
        if publishedRootCatalogShardsByRootID[rootEpoch.rootID] == nil {
            _ = await ensureCodemapGraphIndexCatalogShard(authority: authority)
            guard codemapAuthorityIsCurrent(authority), !codemapGraphIndexCatalogIsFenced(rootEpoch: rootEpoch)
            else { return .stale }
        }
        guard let current = codemapGraphIndexCatalogShardAndToken(authority: authority) else {
            return .unavailable(.catalogNotReady)
        }
        return current.token == token ? .current : .stale
    }

    func acceptCodemapMarkerReadinessUpdate(
        _ update: WorkspaceCodemapMarkerReadinessUpdate,
        authority: CodemapRootAuthority
    ) async -> Bool {
        guard update.rootEpoch == authority.rootEpoch,
              codemapAuthorityIsCurrent(authority),
              !codemapGraphIndexCatalogIsFenced(rootEpoch: authority.rootEpoch),
              let initialSession = codemapSessionsByRootEpoch[authority.rootEpoch],
              initialSession.authority == authority
        else { return false }

        let securityExcludedPaths = Set(update.changes.compactMap { change -> String? in
            guard change.state == .securityExcluded,
                  change.standardizedRelativePath == StandardizedPath.relative(change.standardizedRelativePath),
                  !change.standardizedRelativePath.isEmpty,
                  let state = rootStatesByID[authority.rootEpoch.rootID],
                  state.fileIDsByRelativePath[change.standardizedRelativePath] == change.fileID,
                  let file = filesByID[change.fileID],
                  file.rootID == authority.rootEpoch.rootID,
                  file.standardizedRelativePath == change.standardizedRelativePath
            else { return nil }
            let pathGeneration = initialSession.pathGenerationsByRelativePath[change.standardizedRelativePath]
                ?? authority.ingressGeneration
            guard change.requestGeneration == pathGeneration,
                  change.pathGeneration == pathGeneration
            else { return nil }
            return change.standardizedRelativePath
        })
        if !securityExcludedPaths.isEmpty {
            guard let fence = destructiveCodemapGraphFence(
                rootID: authority.rootEpoch.rootID,
                commands: [.securityExcluded(securityExcludedPaths)]
            ), let engine = initialSession.engine,
            let graph = await engine.selectionGraph(rootEpoch: authority.rootEpoch)
            else { return false }
            switch await graph.latestSnapshot() {
            case .pending:
                break
            case .ready:
                guard case .fenced = await graph.fenceFiles(
                    fileIDs: fence.fileIDs,
                    reason: fence.reason
                ) else { return false }
            case .revoked:
                return false
            }
        }

        guard codemapAuthorityIsCurrent(authority),
              !codemapGraphIndexCatalogIsFenced(rootEpoch: authority.rootEpoch),
              var session = codemapSessionsByRootEpoch[authority.rootEpoch],
              session.authority == authority
        else { return false }
        var appliedChanges: [WorkspaceCodemapMarkerReadinessChange] = []
        for change in update.changes {
            guard change.standardizedRelativePath == StandardizedPath.relative(
                change.standardizedRelativePath
            ),
                !change.standardizedRelativePath.isEmpty,
                !codemapPathIsFenced(
                    rootEpoch: authority.rootEpoch,
                    relativePath: change.standardizedRelativePath
                ),
                let state = rootStatesByID[authority.rootEpoch.rootID],
                state.fileIDsByRelativePath[change.standardizedRelativePath] == change.fileID,
                let file = filesByID[change.fileID],
                file.rootID == authority.rootEpoch.rootID,
                file.standardizedRelativePath == change.standardizedRelativePath
            else { continue }
            let pathGeneration = session.pathGenerationsByRelativePath[change.standardizedRelativePath]
                ?? authority.ingressGeneration
            guard change.requestGeneration == pathGeneration,
                  change.pathGeneration == pathGeneration
            else { continue }

            switch change.state {
            case .ready:
                guard session.markerReadinessByFileID[change.fileID] != change else { continue }
                session.markerReadinessByFileID[change.fileID] = change
                appliedChanges.append(change)
            case .unavailable, .securityExcluded:
                guard let removed = session.markerReadinessByFileID.removeValue(forKey: change.fileID) else {
                    continue
                }
                appliedChanges.append(WorkspaceCodemapMarkerReadinessChange(
                    fileID: removed.fileID,
                    standardizedRelativePath: removed.standardizedRelativePath,
                    requestGeneration: change.requestGeneration,
                    pathGeneration: change.pathGeneration,
                    state: change.state
                ))
            }
        }

        guard !appliedChanges.isEmpty else { return true }
        session.markerReadinessRevision &+= 1
        let event = WorkspaceCodemapMarkerReadinessEvent(
            rootEpoch: authority.rootEpoch,
            revision: session.markerReadinessRevision,
            changes: appliedChanges
        )
        codemapSessionsByRootEpoch[authority.rootEpoch] = session
        #if DEBUG
            WorkspaceContextStartupInstrumentation.recordBenchmarkMarkerPublication(
                tag: WorkspaceContextStartupInstrumentation.currentBenchmarkMetricTag,
                rootID: authority.rootEpoch.rootID,
                rootLifetimeID: authority.rootEpoch.rootLifetimeID,
                revision: session.markerReadinessRevision,
                effectiveChangeCount: appliedChanges.count,
                source: .publishedUpdate
            )
        #endif
        yieldCodemapMarkerReadiness(event)
        return true
    }

    #if DEBUG
        func acceptCodemapMarkerReadinessUpdateForTesting(
            _ update: WorkspaceCodemapMarkerReadinessUpdate
        ) async -> Bool {
            guard let authority = codemapSessionsByRootEpoch[update.rootEpoch]?.authority else {
                return false
            }
            return await acceptCodemapMarkerReadinessUpdate(update, authority: authority)
        }

        func codemapMarkerReadinessSnapshotForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (revision: UInt64, changes: [WorkspaceCodemapMarkerReadinessChange])? {
            codemapSessionsByRootEpoch[rootEpoch].map {
                (
                    revision: $0.markerReadinessRevision,
                    changes: $0.markerReadinessByFileID.values.sorted {
                        $0.standardizedRelativePath < $1.standardizedRelativePath
                    }
                )
            }
        }

        @discardableResult
        func clearCodemapMarkerReadinessForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            fileID: UUID
        ) -> Bool {
            guard var session = codemapSessionsByRootEpoch[rootEpoch],
                  let removed = session.markerReadinessByFileID.removeValue(forKey: fileID)
            else { return false }
            let pathGeneration = session.pathGenerationsByRelativePath[
                removed.standardizedRelativePath
            ] ?? session.authority.ingressGeneration
            let change = WorkspaceCodemapMarkerReadinessChange(
                fileID: removed.fileID,
                standardizedRelativePath: removed.standardizedRelativePath,
                requestGeneration: pathGeneration,
                pathGeneration: pathGeneration,
                state: .unavailable
            )
            session.markerReadinessRevision &+= 1
            codemapSessionsByRootEpoch[rootEpoch] = session
            yieldCodemapMarkerReadiness(WorkspaceCodemapMarkerReadinessEvent(
                rootEpoch: rootEpoch,
                revision: session.markerReadinessRevision,
                changes: [change]
            ))
            return true
        }
    #endif

    func codemapManifestCandidate(
        rootEpoch: WorkspaceCodemapRootEpoch,
        relativePath: String,
        authority: CodemapRootAuthority
    ) -> WorkspaceCodemapManifestBindingCandidate? {
        guard rootEpoch == authority.rootEpoch,
              codemapAuthorityIsCurrent(authority),
              let state = rootStatesByID[rootEpoch.rootID],
              let session = codemapSessionsByRootEpoch[rootEpoch],
              session.authority == authority
        else { return nil }
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !StandardizedPath.containsNUL(relativePath),
              standardizedRelativePath == relativePath,
              standardizedRelativePath != "..",
              !standardizedRelativePath.hasPrefix("../"),
              let fileID = state.fileIDsByRelativePath[standardizedRelativePath],
              let file = filesByID[fileID],
              file.rootID == rootEpoch.rootID,
              file.standardizedRelativePath == standardizedRelativePath,
              let identity = WorkspaceCodemapArtifactBindingIdentity(
                  rootID: rootEpoch.rootID,
                  rootLifetimeID: rootEpoch.rootLifetimeID,
                  fileID: file.id,
                  standardizedRootPath: authority.standardizedRootPath,
                  standardizedRelativePath: standardizedRelativePath,
                  standardizedFullPath: file.standardizedFullPath
              )
        else { return nil }
        let pathGeneration = session.pathGenerationsByRelativePath[standardizedRelativePath]
            ?? authority.ingressGeneration
        guard pathGeneration > 0 else { return nil }
        return WorkspaceCodemapManifestBindingCandidate(
            identity: identity,
            requestGeneration: pathGeneration,
            pathGeneration: pathGeneration,
            ingressGeneration: authority.ingressGeneration
        )
    }

    func readCodemapSource(
        identity: WorkspaceCodemapArtifactBindingIdentity,
        expectedFingerprint: GitBlobLStatFingerprint,
        maximumBytes: Int64,
        ownerID: UUID,
        authority: CodemapRootAuthority
    ) async throws -> ValidatedRawFileContentSnapshot {
        guard WorkspaceCodemapRootEpoch(
            rootID: identity.rootID,
            rootLifetimeID: identity.rootLifetimeID
        ) == authority.rootEpoch,
            codemapAuthorityIsCurrent(authority),
            let state = rootStatesByID[identity.rootID],
            state.root.standardizedFullPath == identity.standardizedRootPath,
            let fileID = state.fileIDsByRelativePath[identity.standardizedRelativePath],
            fileID == identity.fileID,
            let file = filesByID[fileID],
            file.standardizedFullPath == identity.standardizedFullPath
        else {
            throw WorkspaceCodemapBindingIntegrationRoutingError.routeDetached(authority.rootEpoch)
        }

        let snapshot = try await state.service.loadValidatedRawContent(
            ofRelativePath: identity.standardizedRelativePath,
            expectedFingerprint: FileContentFingerprint(
                deviceID: expectedFingerprint.device,
                fileNumber: expectedFingerprint.inode,
                byteSize: expectedFingerprint.size,
                modificationSeconds: expectedFingerprint.modificationSeconds,
                modificationNanoseconds: expectedFingerprint.modificationNanoseconds,
                statusChangeSeconds: expectedFingerprint.changeSeconds,
                statusChangeNanoseconds: expectedFingerprint.changeNanoseconds
            ),
            maximumBytes: maximumBytes,
            workloadClass: .codemap,
            schedulerOwnerID: ownerID
        )
        guard codemapAuthorityIsCurrent(authority),
              let currentState = rootStatesByID[identity.rootID],
              currentState.lifetimeID == identity.rootLifetimeID,
              currentState.root.standardizedFullPath == identity.standardizedRootPath,
              currentState.fileIDsByRelativePath[identity.standardizedRelativePath] == identity.fileID,
              let currentFile = filesByID[identity.fileID],
              currentFile.standardizedFullPath == identity.standardizedFullPath
        else {
            throw WorkspaceCodemapBindingIntegrationRoutingError.routeDetached(authority.rootEpoch)
        }
        return snapshot
    }

    func codemapAuthorityMatchesLoadedRoot(
        _ authority: CodemapRootAuthority
    ) -> Bool {
        guard let state = rootStatesByID[authority.rootEpoch.rootID],
              state.lifetimeID == authority.rootEpoch.rootLifetimeID,
              state.root.standardizedFullPath == authority.standardizedRootPath
        else { return false }
        return true
    }

    func codemapPreflightAuthorityIsCurrent(
        _ authority: CodemapRootAuthority
    ) -> Bool {
        codemapAuthorityMatchesLoadedRoot(authority)
            && codemapAuthorityGenerationsByRootEpoch[authority.rootEpoch]
            == authority.catalogGeneration
    }

    func codemapAuthorityIsCurrent(
        _ authority: CodemapRootAuthority
    ) -> Bool {
        codemapSessionsByRootEpoch[authority.rootEpoch]?.authority == authority &&
            codemapAuthorityMatchesLoadedRoot(authority)
    }

    func codemapDemandIsCurrent(
        _ ticket: WorkspaceCodemapArtifactDemandTicket
    ) -> Bool {
        guard ticket.requestGeneration > 0,
              ticket.catalogGeneration > 0,
              ticket.pathGeneration > 0,
              ticket.ingressGeneration > 0,
              ticket.requestGeneration == ticket.pathGeneration,
              let session = codemapSessionsByRootEpoch[ticket.rootEpoch],
              session.authority.catalogGeneration == ticket.catalogGeneration,
              session.authority.ingressGeneration == ticket.ingressGeneration,
              codemapAuthorityIsCurrent(session.authority),
              let record = session.demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket),
              (
                  session.pathGenerationsByRelativePath[record.identity.standardizedRelativePath]
                      ?? session.authority.ingressGeneration
              ) == ticket.pathGeneration,
              let state = rootStatesByID[ticket.rootEpoch.rootID],
              state.fileIDsByRelativePath[record.identity.standardizedRelativePath] == ticket.fileID,
              filesByID[ticket.fileID]?.rootID == ticket.rootEpoch.rootID
        else { return false }
        return true
    }

    func retainedCodemapTicket(
        for ticket: WorkspaceCodemapArtifactDemandTicket
    ) -> WorkspaceCodemapArtifactDemandTicket {
        WorkspaceCodemapArtifactDemandTicket(
            retainID: UUID(),
            requestID: ticket.requestID,
            rootEpoch: ticket.rootEpoch,
            fileID: ticket.fileID,
            requestGeneration: ticket.requestGeneration,
            catalogGeneration: ticket.catalogGeneration,
            pathGeneration: ticket.pathGeneration,
            ingressGeneration: ticket.ingressGeneration
        )
    }

    func codemapTicketsShareDemand(
        _ lhs: WorkspaceCodemapArtifactDemandTicket,
        _ rhs: WorkspaceCodemapArtifactDemandTicket
    ) -> Bool {
        lhs.requestID == rhs.requestID &&
            lhs.rootEpoch == rhs.rootEpoch &&
            lhs.fileID == rhs.fileID &&
            lhs.requestGeneration == rhs.requestGeneration &&
            lhs.catalogGeneration == rhs.catalogGeneration &&
            lhs.pathGeneration == rhs.pathGeneration &&
            lhs.ingressGeneration == rhs.ingressGeneration
    }

    func codemapDemandResult(
        _ result: WorkspaceCodemapArtifactDemandResult,
        for ticket: WorkspaceCodemapArtifactDemandTicket
    ) -> WorkspaceCodemapArtifactDemandResult {
        switch result {
        case .unavailable:
            result
        case .pending:
            .pending(ticket)
        case let .ready(ready):
            .ready(WorkspaceCodemapArtifactDemandReady(
                ticket: ticket,
                identity: ready.identity,
                snapshot: ready.snapshot,
                handle: ready.handle
            ))
        }
    }

    func codemapPresentationReadyMatches(
        _ ready: WorkspaceCodemapArtifactDemandReady,
        demandRecord: CodemapDemandRecord,
        entry: WorkspaceCodemapFrozenPresentationEntry
    ) -> Bool {
        let ticket = entry.ticket
        return codemapTicketsShareDemand(demandRecord.ticket, ticket) &&
            codemapTicketsShareDemand(ready.ticket, ticket) &&
            ready.identity == demandRecord.identity &&
            ready.identity.rootID == ticket.rootEpoch.rootID &&
            ready.identity.rootLifetimeID == ticket.rootEpoch.rootLifetimeID &&
            ready.identity.fileID == ticket.fileID &&
            ready.identity.standardizedRelativePath ==
            entry.logicalPath.standardizedRelativePath &&
            ready.snapshot.rootEpoch == ticket.rootEpoch &&
            ready.snapshot.fileID == ticket.fileID &&
            ready.snapshot.standardizedRelativePath ==
            entry.logicalPath.standardizedRelativePath &&
            ready.snapshot.requestGeneration == ticket.requestGeneration &&
            ready.snapshot.artifactKey == entry.artifactKey &&
            ready.snapshot.outcome == entry.outcome
    }

    func codemapUnavailableIsStable(
        _ reason: WorkspaceCodemapArtifactDemandUnavailableReason
    ) -> Bool {
        switch reason {
        case .rootNotLoaded, .fileNotCataloged, .unsupportedFileType:
            true
        case let .rootTerminal(reason):
            reason != .releasedRootEpoch
        case let .demandUnavailable(reason):
            reason != .transient
        case .rootTransient, .busy, .rejected, .routeConflict, .registrationFailed,
             .runtimeFailure, .staleCurrentness, .cancelled:
            false
        }
    }

    func codemapPathIsFenced(
        rootEpoch: WorkspaceCodemapRootEpoch,
        relativePath: String
    ) -> Bool {
        let path = StandardizedPath.relative(relativePath)
        return codemapPathInvalidationFlightsByRootEpoch[rootEpoch] != nil
            || codemapPathFenceTokensByID.values.contains {
                $0.rootEpoch == rootEpoch && $0.standardizedRelativePaths.contains(path)
            }
    }
}
