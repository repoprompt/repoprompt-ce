import Foundation
import OSLog
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptPersistence
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore

extension WorkspaceCodemapBindingEngine {
    func mergeManifestChanges(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        writerAuthority: CodeMapRootManifestWriterAuthorityToken,
        previouslyObservedAuthority: CodeMapRootManifestAuthority?,
        upserts: [CodeMapRootManifestRecord],
        removals: Set<String>
    ) async throws -> ManifestMergeOutcome {
        #if DEBUG
            guard let debugContext = Self.debugManifestStoreAttemptContext else {
                preconditionFailure("Missing DEBUG manifest store attempt context.")
            }
        #endif
        var predecessor = previouslyObservedAuthority
        for attempt in 0 ... 1 {
            guard await manifestPublicationIsEnabled() else { throw CancellationError() }
            do {
                #if DEBUG
                    let retryKind: WorkspaceCodemapManifestMeasurementRetryKind = if attempt > 0 {
                        .authority
                    } else if debugContext.deferredRetry {
                        .deferred
                    } else {
                        .none
                    }
                    let writeResult = try await debugMergeCurrentManifest(
                        namespace: namespace,
                        authority: authority,
                        writerAuthority: writerAuthority,
                        replacingPreviouslyObservedAuthority: predecessor,
                        upserting: upserts,
                        removing: removals,
                        debugContext: debugContext,
                        retryKind: retryKind,
                        mutationByteCount: debugContext.mutationByteCount
                    )
                #else
                    let writeResult = try await runtime.manifestStore.mergeCurrentManifest(
                        namespace: namespace,
                        authority: authority,
                        writerAuthority: writerAuthority,
                        replacingPreviouslyObservedAuthority: predecessor,
                        upserting: upserts,
                        removing: removals,
                        lastAccessEpochSeconds: accessEpochSeconds()
                    )
                #endif
                return ManifestMergeOutcome(
                    writeResult: writeResult,
                    observedPredecessorAuthority: predecessor
                )
            } catch CodeMapRootManifestStoreError.quotaExceeded {
                let writeResult = try await mergeManifestRetainingBoundedSubset(
                    namespace: namespace,
                    authority: authority,
                    writerAuthority: writerAuthority,
                    previouslyObservedAuthority: predecessor,
                    upserts: upserts,
                    removals: removals
                )
                return ManifestMergeOutcome(
                    writeResult: writeResult,
                    observedPredecessorAuthority: predecessor
                )
            } catch CodeMapRootManifestModelError.inputTooLarge {
                let writeResult = try await mergeManifestRetainingBoundedSubset(
                    namespace: namespace,
                    authority: authority,
                    writerAuthority: writerAuthority,
                    previouslyObservedAuthority: predecessor,
                    upserts: upserts,
                    removals: removals
                )
                return ManifestMergeOutcome(
                    writeResult: writeResult,
                    observedPredecessorAuthority: predecessor
                )
            } catch CodeMapRootManifestModelError.invalidContribution {
                let writeResult = try await mergeManifestRetainingBoundedSubset(
                    namespace: namespace,
                    authority: authority,
                    writerAuthority: writerAuthority,
                    previouslyObservedAuthority: predecessor,
                    upserts: upserts,
                    removals: removals
                )
                return ManifestMergeOutcome(
                    writeResult: writeResult,
                    observedPredecessorAuthority: predecessor
                )
            } catch CodeMapRootManifestModelError.staleAuthority where attempt == 0 {
                guard await runtime.manifestStore.manifestWriterAuthorityIsCurrent(writerAuthority) else {
                    throw CodeMapRootManifestStoreError.staleWriterAuthority
                }
                let load = try await runtime.manifestStore.loadCurrentManifest(
                    namespace: namespace,
                    currentAuthority: authority
                )
                predecessor = switch load {
                case .miss:
                    nil
                case let .stale(existingAuthority):
                    existingAuthority
                case let .hit(snapshot):
                    snapshot.authority
                }
                if let predecessor, predecessor != authority,
                   predecessor.authorityGeneration >= authority.authorityGeneration
                {
                    throw WorkspaceCodemapObservedStaleAuthorityError(
                        currentAuthority: authority,
                        observedPredecessorAuthority: predecessor
                    )
                }
            }
        }
        throw WorkspaceCodemapObservedStaleAuthorityError(
            currentAuthority: authority,
            observedPredecessorAuthority: predecessor
        )
    }

    func mergeManifestRetainingBoundedSubset(
        namespace: CodeMapRootManifestNamespace,
        authority: CodeMapRootManifestAuthority,
        writerAuthority: CodeMapRootManifestWriterAuthorityToken,
        previouslyObservedAuthority: CodeMapRootManifestAuthority?,
        upserts: [CodeMapRootManifestRecord],
        removals: Set<String>
    ) async throws -> CodeMapRootManifestWriteResult {
        #if DEBUG
            guard let debugContext = Self.debugManifestStoreAttemptContext else {
                preconditionFailure("Missing DEBUG manifest store attempt context.")
            }
        #endif
        guard await runtime.manifestStore.manifestWriterAuthorityIsCurrent(writerAuthority) else {
            throw CodeMapRootManifestStoreError.staleWriterAuthority
        }
        let load = try await runtime.manifestStore.loadCurrentManifest(
            namespace: namespace,
            currentAuthority: authority
        )
        var recordsByPath: [String: CodeMapRootManifestRecord] = [:]
        switch load {
        case .miss:
            break
        case let .stale(existingAuthority):
            guard existingAuthority == previouslyObservedAuthority,
                  existingAuthority.authorityGeneration < authority.authorityGeneration
            else {
                throw WorkspaceCodemapObservedStaleAuthorityError(
                    currentAuthority: authority,
                    observedPredecessorAuthority: existingAuthority
                )
            }
        case let .hit(snapshot):
            recordsByPath = Dictionary(
                uniqueKeysWithValues: snapshot.records.map { ($0.repositoryRelativePath, $0) }
            )
        }
        for path in removals {
            recordsByPath.removeValue(forKey: path)
        }
        for record in upserts {
            recordsByPath[record.repositoryRelativePath] = record
        }
        let ordered = recordsByPath.values.filter { record in
            switch record.outcome {
            case .ready, .readyNoSymbols:
                record.contributionEnvelope != nil
            case .terminalOversize, .terminalDecodeFailure, .terminalParseFailure:
                true
            }
        }.sorted {
            $0.repositoryRelativePath.utf8.lexicographicallyPrecedes($1.repositoryRelativePath.utf8)
        }
        var retainedCount = min(ordered.count, CodeMapRootManifestCodec.maximumRecordCount)
        while true {
            guard await manifestPublicationIsEnabled() else { throw CancellationError() }
            let retained = Array(ordered.prefix(retainedCount))
            let retainedPaths = Set(retained.map(\.repositoryRelativePath))
            let evictedPaths = Set(ordered.lazy.map(\.repositoryRelativePath)).subtracting(retainedPaths)
            do {
                let retainedRemovals = removals.union(evictedPaths)
                #if DEBUG
                    let retainedUpsertByteCount = retained.reduce(UInt64(0)) { partial, record in
                        addingSaturating(partial, manifestMutationByteCount(.upsert(record)))
                    }
                    let retainedRemovalByteCount = retainedRemovals.reduce(UInt64(0)) { partial, path in
                        addingSaturating(
                            partial,
                            manifestMutationByteCount(.remove(repositoryRelativePath: path))
                        )
                    }
                    let retainedMutationByteCount = addingSaturating(
                        retainedUpsertByteCount,
                        retainedRemovalByteCount
                    )
                    return try await debugMergeCurrentManifest(
                        namespace: namespace,
                        authority: authority,
                        writerAuthority: writerAuthority,
                        replacingPreviouslyObservedAuthority: previouslyObservedAuthority,
                        upserting: retained,
                        removing: retainedRemovals,
                        debugContext: debugContext,
                        retryKind: .boundedSubset,
                        mutationByteCount: retainedMutationByteCount
                    )
                #else
                    return try await runtime.manifestStore.mergeCurrentManifest(
                        namespace: namespace,
                        authority: authority,
                        writerAuthority: writerAuthority,
                        replacingPreviouslyObservedAuthority: previouslyObservedAuthority,
                        upserting: retained,
                        removing: retainedRemovals,
                        lastAccessEpochSeconds: accessEpochSeconds()
                    )
                #endif
            } catch CodeMapRootManifestStoreError.quotaExceeded where retainedCount > 0 {
                retainedCount /= 2
            } catch CodeMapRootManifestModelError.inputTooLarge where retainedCount > 0 {
                retainedCount /= 2
            }
        }
    }

    func waitForManifestRevision(
        scope: PipelineScope,
        revision: UInt64,
        workKey: ManifestWriterWorkKey,
        namespace: CodeMapRootManifestNamespace
    ) async -> ManifestRevisionCompletion {
        guard !manifestPublicationDisabled, !Task.isCancelled else { return .discarded }
        guard case let .eligible(session)? = roots[scope.rootEpoch],
              let pipeline = session.pipelines[scope.pipelineIdentity],
              let gitPipeline = pipeline.git
        else { return .discarded }
        if gitPipeline.persistedManifestRevision >= revision {
            return .persisted
        }
        let waiterID = UUID()
        guard workKey.sessionID == session.id,
              workKey.pipelineSessionID == pipeline.id,
              gitPipeline.namespace == namespace
        else { return .discarded }
        pendingManifestWaiterInstalls.insert(waiterID)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pendingManifestWaiterInstalls.remove(waiterID)
                if cancelledManifestWaiterInstalls.remove(waiterID) != nil {
                    continuation.resume(returning: .discarded)
                    return
                }
                guard !Task.isCancelled,
                      case let .eligible(currentSession)? = roots[scope.rootEpoch],
                      currentSession.id == workKey.sessionID,
                      let currentPipeline = currentSession.pipelines[scope.pipelineIdentity],
                      let currentGitPipeline = currentPipeline.git,
                      currentPipeline.id == workKey.pipelineSessionID,
                      currentGitPipeline.namespace == namespace
                else {
                    continuation.resume(returning: .discarded)
                    return
                }
                if currentGitPipeline.persistedManifestRevision >= revision {
                    continuation.resume(returning: .persisted)
                    return
                }
                var state = manifestWriters[namespace] ?? ManifestWriterState()
                let hasRelevantWork = state.queuedWork.contains {
                    $0.workKey == workKey && $0.revision >= revision
                } || state.deferredWork.contains {
                    $0.workKey == workKey && $0.revision >= revision
                } || (
                    state.deferredHeadBatch?.workKey == workKey &&
                        (state.deferredHeadBatch?.highestRevision ?? 0) >= revision
                ) || (
                    state.inFlightBatch?.workKey == workKey &&
                        (state.inFlightBatch?.highestRevision ?? 0) >= revision
                )
                guard hasRelevantWork else {
                    continuation.resume(returning: .failed)
                    return
                }
                state.waitersByWorkKey[workKey, default: []].append(ManifestWriteWaiter(
                    id: waiterID,
                    revision: revision,
                    continuation: continuation
                ))
                state.waiterWorkKeyByID[waiterID] = workKey
                manifestWriters[namespace] = state
                emit(.manifestWaiterInstalled, rootEpoch: scope.rootEpoch, numericValue: revision)
            }
        } onCancel: {
            Task { await self.cancelManifestWaiter(namespace: namespace, waiterID: waiterID) }
        }
    }

    func cancelManifestWaiter(
        namespace: CodeMapRootManifestNamespace,
        waiterID: UUID
    ) {
        guard var state = manifestWriters[namespace],
              let workKey = state.waiterWorkKeyByID[waiterID],
              var waiters = state.waitersByWorkKey[workKey],
              let index = waiters.firstIndex(where: { $0.id == waiterID })
        else {
            if pendingManifestWaiterInstalls.contains(waiterID) {
                cancelledManifestWaiterInstalls.insert(waiterID)
            }
            return
        }
        state.waiterWorkKeyByID.removeValue(forKey: waiterID)
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            state.waitersByWorkKey.removeValue(forKey: workKey)
        } else {
            state.waitersByWorkKey[workKey] = waiters
        }
        storeManifestWriterState(state, namespace: namespace)
        waiter.continuation.resume(returning: .discarded)
    }

    func detachManifestWriters(rootEpoch: WorkspaceCodemapRootEpoch) {
        for namespace in Array(manifestWriters.keys) {
            guard var state = manifestWriters[namespace] else { continue }
            state.queuedWork.removeAll { $0.workKey.scope.rootEpoch == rootEpoch }
            state.deferredWork.removeAll { $0.workKey.scope.rootEpoch == rootEpoch }
            if state.deferredHeadBatch?.workKey.scope.rootEpoch == rootEpoch {
                state.deferredHeadBatch = nil
                state.deferredFailureCount = 0
            }
            let detachedKeys = state.waitersByWorkKey.keys.filter { $0.scope.rootEpoch == rootEpoch }
            let detached = detachedKeys.flatMap { state.waitersByWorkKey.removeValue(forKey: $0) ?? [] }
            for waiter in detached {
                state.waiterWorkKeyByID.removeValue(forKey: waiter.id)
            }
            if state.writerID == nil {
                if state.deferredHeadBatch == nil,
                   state.deferredWork.isEmpty,
                   state.queuedWork.isEmpty
                {
                    state.retryTask?.cancel()
                    state.retryTask = nil
                    state.retryID = nil
                } else if state.retryTask == nil {
                    if state.deferredHeadBatch != nil || !state.deferredWork.isEmpty {
                        scheduleDeferredManifestRetry(in: &state, namespace: namespace)
                    } else {
                        startManifestWriter(in: &state, namespace: namespace)
                    }
                }
            }
            storeManifestWriterState(state, namespace: namespace)
            for waiter in detached {
                waiter.continuation.resume(returning: .discarded)
            }
        }
    }

    func cancelAllManifestWriters() -> [Task<Void, Never>] {
        let states = Array(manifestWriters.values)
        manifestWriters.removeAll()
        pendingManifestWaiterInstalls.removeAll()
        cancelledManifestWaiterInstalls.removeAll()
        return cancelManifestWriterTasks(states)
    }

    func cancelManifestWriterTasks(_ states: [ManifestWriterState]) -> [Task<Void, Never>] {
        for state in states {
            state.task?.cancel()
            state.retryTask?.cancel()
            for waiter in state.waitersByWorkKey.values.joined() {
                waiter.continuation.resume(returning: .discarded)
            }
        }
        return states.flatMap { [$0.task, $0.retryTask].compactMap(\.self) }
    }

    func detachManifestAdoptionOperations(rootEpoch: WorkspaceCodemapRootEpoch) {
        for scope in Array(manifestAdoptionOperations.keys) where scope.rootEpoch == rootEpoch {
            guard let operation = manifestAdoptionOperations.removeValue(forKey: scope) else { continue }
            operation.task.cancel()
            drainingManifestAdoptionTasks[operation.attempt.operationID] = operation.task
            for waiter in operation.waiters.values {
                waiter.resume()
            }
        }
    }

    func invalidatePaths(
        _ rootEpoch: WorkspaceCodemapRootEpoch,
        paths: Set<String>,
        reason: WorkspaceCodemapLiveOverlayInvalidationReason
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        let safePaths = Set(paths.compactMap(safeRelativePath))
        guard !safePaths.isEmpty else {
            return WorkspaceCodemapBindingInvalidationResult(
                revokedOverlayCount: 0,
                cancelledRequestCount: 0,
                manifestWriteFailed: false
            )
        }
        if case let .registering(attempt)? = roots[rootEpoch] {
            replacementCancelledRegistrationAttemptIDs.insert(attempt.id)
            roots.removeValue(forKey: rootEpoch)
            pruneAdmissionHistory()
            await capabilityService.invalidateForAuthorityReplacement(rootEpoch: rootEpoch)
            await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
            _ = await overlay.unregister(rootEpoch: rootEpoch)
            emit(.invalidation, rootEpoch: rootEpoch, invalidationReason: reason)
            return WorkspaceCodemapBindingInvalidationResult(
                revokedOverlayCount: 0,
                cancelledRequestCount: 0,
                manifestWriteFailed: false
            )
        }
        guard case var .eligible(session)? = roots[rootEpoch] else {
            return WorkspaceCodemapBindingInvalidationResult(
                revokedOverlayCount: 0,
                cancelledRequestCount: 0,
                manifestWriteFailed: false
            )
        }
        guard session.invalidationGeneration < UInt64.max,
              session.pipelines.values.allSatisfy({ ($0.git?.manifestRevision ?? 0) < UInt64.max }),
              safePaths.allSatisfy({ (session.pathGenerations[$0] ?? 0) < UInt64.max })
        else {
            return await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .authorityChanged)
        }

        _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)

        session.invalidationGeneration += 1
        for path in safePaths {
            session.pathGenerations[path] = (
                session.pathGenerations[path] ?? session.registration.ingressGeneration
            ) + 1
        }
        var manifestRemovals: [CodeMapPipelineIdentity: [ManifestMutation]] = [:]
        for identity in session.pipelines.keys {
            for path in safePaths {
                if let prefix = session.capability.gitCapability?.repositoryRelativeLoadedRootPrefix,
                   let repositoryPath = repositoryPath(
                       loadedRootRelativePath: path,
                       prefix: prefix
                   )
                {
                    manifestRemovals[identity, default: []].append(
                        .remove(repositoryRelativePath: repositoryPath)
                    )
                }
            }
        }
        roots[rootEpoch] = .eligible(session)
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)
        let requestIDs = activeRequests.values.filter {
            $0.rootEpoch == rootEpoch && safePaths.contains($0.relativePath)
        }.map(\.id)
        let queuedIDs = queuedRequests.values.filter {
            $0.rootEpoch == rootEpoch && safePaths.contains($0.demand.identity.standardizedRelativePath)
        }.map(\.id)
        let cancellationBatch = synchronouslyCancelRequests(requestIDs + queuedIDs)

        let revoked = await overlay.invalidatePaths(
            rootEpoch: rootEpoch,
            standardizedRelativePaths: safePaths,
            reason: reason
        )
        releaseRetainedAdoptionPaths(safePaths, rootEpoch: rootEpoch)
        pruneAdmissionHistory()
        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)
        var failed = false
        for (pipelineIdentity, mutations) in manifestRemovals where !mutations.isEmpty {
            for batch in boundedManifestMutationBatches(mutations) {
                let submission = await submitManifestMutations(
                    rootEpoch: rootEpoch,
                    pipelineIdentity: pipelineIdentity,
                    mutations: batch,
                    proof: .session(invalidationGeneration: session.invalidationGeneration),
                    retainRecordsInMemory: true
                )
                if case .persisted = submission {
                    continue
                } else {
                    failed = true
                }
            }
        }
        recordCancellationTelemetry(cancellationBatch.cancelledRequestCount)
        emit(
            .invalidation,
            rootEpoch: rootEpoch,
            numericValue: UInt64(revoked),
            invalidationReason: reason
        )
        return WorkspaceCodemapBindingInvalidationResult(
            revokedOverlayCount: revoked,
            cancelledRequestCount: cancellationBatch.cancelledRequestCount,
            manifestWriteFailed: failed
        )
    }

    func invalidateRootAuthority(
        rootEpoch: WorkspaceCodemapRootEpoch,
        reason: WorkspaceCodemapLiveOverlayInvalidationReason,
        expecting expectation: SessionAuthorityExpectation? = nil
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        if case let .registering(attempt)? = roots[rootEpoch] {
            // A fenced invalidation names one already eligible session. A registration attempt is
            // never that session, and cancelling it here would destroy the replacement instead of
            // the authority the caller actually validated.
            guard expectation == nil else {
                return WorkspaceCodemapBindingInvalidationResult(
                    revokedOverlayCount: 0,
                    cancelledRequestCount: 0,
                    manifestWriteFailed: false
                )
            }
            replacementCancelledRegistrationAttemptIDs.insert(attempt.id)
            roots.removeValue(forKey: rootEpoch)
            pruneAdmissionHistory()
            let detachedAttemptGraphRoot = detachGraphRoot(rootEpoch: rootEpoch)
            await capabilityService.invalidateForAuthorityReplacement(rootEpoch: rootEpoch)
            await shutdownDetachedGraphRoot(detachedAttemptGraphRoot, reason: .rootUnloaded)
            _ = await overlay.unregister(rootEpoch: rootEpoch)
            emit(.invalidation, rootEpoch: rootEpoch, invalidationReason: reason)
            return WorkspaceCodemapBindingInvalidationResult(
                revokedOverlayCount: 0,
                cancelledRequestCount: 0,
                manifestWriteFailed: false
            )
        }
        guard case let .eligible(session)? = roots[rootEpoch],
              expectation.map({ sessionIsCurrent($0, rootEpoch: rootEpoch) }) ?? true
        else {
            return WorkspaceCodemapBindingInvalidationResult(
                revokedOverlayCount: 0,
                cancelledRequestCount: 0,
                manifestWriteFailed: false
            )
        }
        // Everything this epoch owns is detached before the first suspension below. `registerRoot`
        // may install a replacement over the `.unavailable(.unresolved)` state written here, so any
        // later epoch lookup could act on that replacement instead of the session being revoked.
        // After this point only captured resources and authority-fenced calls are used.
        _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)
        graphIndexFileFaults.removeValue(forKey: rootEpoch)
        let requestIDs = activeRequests.values.filter { $0.rootEpoch == rootEpoch }.map(\.id)
        let queuedIDs = queuedRequests.values.filter { $0.rootEpoch == rootEpoch }.map(\.id)
        roots[rootEpoch] = .unavailable(UnavailableRoot(
            registration: session.registration,
            state: .unresolved
        ))
        detachManifestWriters(rootEpoch: rootEpoch)
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)
        let cancellationBatch = synchronouslyCancelRequests(requestIDs + queuedIDs)
        let detachedGraphRoot = detachGraphRoot(rootEpoch: rootEpoch)
        adoptionReservations = adoptionReservations.filter { $0.key.rootEpoch != rootEpoch }
        retainedAdoptions = retainedAdoptions.filter { $0.key.rootEpoch != rootEpoch }
        pruneAdmissionHistory()

        if reason == .authorityChanged {
            // Same-epoch authority replacement must drop the actor record too, or the replacement
            // registration would be handed the revoked capability again. This is non-tombstoning:
            // the retained high-water generation keeps the next authority strictly newer, and the
            // old Git layout is released with the record.
            await capabilityService.invalidateForAuthorityReplacement(rootEpoch: rootEpoch)
        }
        // A filesystem session never registered a writer session, so there is nothing to end.
        if let writerSession = session.manifest.writerSession {
            await runtime.manifestStore.endManifestWriterSession(writerSession)
        }

        let revoked = await overlay.invalidateRootAuthority(
            rootEpoch: rootEpoch,
            expectedAuthority: session.capability.rootAuthority,
            reason: reason
        )
        await shutdownDetachedGraphRoot(detachedGraphRoot, reason: .rootAuthorityChanged)
        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)
        recordCancellationTelemetry(cancellationBatch.cancelledRequestCount)
        emit(.invalidation, rootEpoch: rootEpoch, invalidationReason: reason)
        return WorkspaceCodemapBindingInvalidationResult(
            revokedOverlayCount: revoked ? 1 : 0,
            cancelledRequestCount: cancellationBatch.cancelledRequestCount,
            manifestWriteFailed: false
        )
    }

    func synchronouslyCancelRequests(
        _ requestIDs: [UUID]
    ) -> SynchronousCancellationBatch {
        var overlayCancellations: [OverlayCancellation] = []
        var cancelledRequestCount = 0
        for requestID in requestIDs {
            if let queued = queuedRequests.removeValue(forKey: requestID) {
                queueOrder.removeAll { $0 == requestID }
                queued.continuation?.resume(returning: .cancelled)
                cancelledRequestCount += 1
                continue
            }
            guard var request = activeRequests.removeValue(forKey: requestID), !request.cancelled else { continue }
            request.cancelled = true
            request.task?.cancel()
            if request.ticket != nil || request.preflight != nil {
                overlayCancellations.append(OverlayCancellation(
                    owner: request.overlayOwner,
                    ticket: request.ticket,
                    preflight: request.preflight
                ))
            }
            request.ticket = nil
            request.preflight = nil
            request.continuation?.resume(returning: .cancelled)
            request.continuation = nil
            if let task = request.task {
                drainingRequestTasks[requestID] = task
            }
            cancelledRequestCount += 1
        }
        scheduleQueuedRequests()
        scheduleGraphIndexAdmissions()
        return SynchronousCancellationBatch(
            overlayCancellations: overlayCancellations,
            cancelledRequestCount: cancelledRequestCount
        )
    }

    func cancelOverlayAssociations(
        _ associations: [OverlayCancellation]
    ) async {
        for association in associations {
            if let owner = association.owner, let ticket = association.ticket {
                _ = await overlay.cancelDemand(owner: owner, ticket: ticket)
            }
            if let preflight = association.preflight {
                _ = await overlay.cancelDemandPreflight(preflight)
            }
        }
    }

    func makeManifestRecord(
        session: Session,
        pipeline: PipelineSession,
        repositoryRelativePath: String,
        gitMode: CodeMapRootManifestGitMode,
        association: VerifiedGitBlobCodeMapLocatorAssociation,
        bindingGeneration: UInt64
    ) throws -> CodeMapRootManifestRecord {
        guard let gitPipeline = pipeline.git else {
            throw WorkspaceCodemapBindingEngineProviderError.unconfigured
        }
        let contribution: CodeMapSelectionGraphContribution? = switch association.outcome {
        case let .ready(artifact):
            CodeMapSelectionGraphContribution(
                artifactKey: association.artifactKey,
                artifact: artifact
            )
        case .readyNoSymbols:
            CodeMapSelectionGraphContribution(
                artifactKey: association.artifactKey,
                definitions: [] as [String],
                references: [] as [String]
            )
        case .oversize, .decodeFailed, .parseFailed:
            nil
        }
        return try CodeMapRootManifestRecord.verifiedClean(
            namespace: gitPipeline.namespace,
            repositoryRelativePath: repositoryRelativePath,
            gitMode: gitMode,
            association: association,
            contribution: contribution,
            authority: gitPipeline.authority,
            bindingGeneration: bindingGeneration
        )
    }

    func gitMode(_ classification: GitBlobIdentityClassification) -> CodeMapRootManifestGitMode? {
        guard let mode = classification.indexEntries.first(where: { $0.stage == 0 })?.mode else {
            return nil
        }
        return try? CodeMapRootManifestGitMode(gitValue: mode)
    }

    func manifestGeneration(_ result: CodeMapRootManifestWriteResult) -> UInt64 {
        switch result {
        case let .inserted(value), let .replaced(value), let .unchanged(value): value
        }
    }

    func repositoryPath(loadedRootRelativePath: String, prefix: String) -> String? {
        guard let path = safeRelativePath(loadedRootRelativePath) else { return nil }
        return prefix.isEmpty ? path : prefix + "/" + path
    }

    func loadedRootPath(repositoryRelativePath: String, prefix: String) -> String? {
        guard let path = safeRelativePath(repositoryRelativePath) else { return nil }
        if prefix.isEmpty {
            return path
        }
        guard path.hasPrefix(prefix + "/") else { return nil }
        return String(path.dropFirst(prefix.count + 1))
    }

    func safeRelativePath(_ path: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let standardized = StandardizedPath.relative(path)
        guard standardized == path,
              standardized != ".",
              standardized != "..",
              !standardized.hasPrefix("../")
        else { return nil }
        return standardized
    }

    func rootEpochPrecedes(_ lhs: WorkspaceCodemapRootEpoch, _ rhs: WorkspaceCodemapRootEpoch) -> Bool {
        let left = lhs.rootID.uuidString + lhs.rootLifetimeID.uuidString
        let right = rhs.rootID.uuidString + rhs.rootLifetimeID.uuidString
        return left < right
    }

    func finishRegistrationOperation(_ operationID: UUID) {
        registrationOperations.remove(operationID)
        guard registrationOperations.isEmpty else { return }
        let waiters = registrationDrainWaiters
        registrationDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForRegistrationOperationsToDrain() async {
        guard !registrationOperations.isEmpty else { return }
        await withCheckedContinuation { continuation in
            registrationDrainWaiters.append(continuation)
        }
    }

    func waitForShutdownCompletion() async {
        guard !shutdownComplete else { return }
        await withCheckedContinuation { continuation in
            shutdownWaiters.append(continuation)
        }
    }

    func releaseCapabilityAfterRegistrationFailure(
        _ attempt: RegistrationAttempt,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        if replacementCancelledRegistrationAttemptIDs.remove(attempt.id) != nil {
            return
        }
        await capabilityService.release(rootEpoch: rootEpoch)
    }

    func registrationAttemptIsCurrent(
        _ attempt: RegistrationAttempt,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        guard case let .registering(current)? = roots[rootEpoch] else { return false }
        return current.id == attempt.id &&
            current.registration == attempt.registration &&
            !current.cancelled
    }

    func finishRegistrationAttempt(
        _ attempt: RegistrationAttempt,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard case let .registering(current)? = roots[rootEpoch], current.id == attempt.id else {
            return
        }
        roots.removeValue(forKey: rootEpoch)
    }

    func addingChecked(_ lhs: Int, _ rhs: Int) -> Int? {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : value
    }

    func addingChecked(_ lhs: UInt64, _ rhs: UInt64) -> UInt64? {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : value
    }

    func addingSaturating(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : value
    }

    func addingSaturating(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : value
    }

    func incrementCounter(
        _ keyPath: WritableKeyPath<WorkspaceCodemapBindingEngineCounters, UInt64>
    ) {
        addToCounter(keyPath, 1)
    }

    func addToCounter(
        _ keyPath: WritableKeyPath<WorkspaceCodemapBindingEngineCounters, UInt64>,
        _ amount: UInt64
    ) {
        counters[keyPath: keyPath] = addingSaturating(counters[keyPath: keyPath], amount)
    }

    /// Bulk cancellation transitions emit one path-free aggregate event whose value matches the counter delta.
    func recordCancellationTelemetry(_ count: Int) {
        guard count > 0 else { return }
        addToCounter(\.cancellations, UInt64(count))
        emit(.cancellation, numericValue: UInt64(count))
    }

    func recordBusy(_ rootEpoch: WorkspaceCodemapRootEpoch?) {
        incrementCounter(\.busyRejections)
        emit(.busy, rootEpoch: rootEpoch)
    }

    func recordFailure(_ rootEpoch: WorkspaceCodemapRootEpoch?) {
        incrementCounter(\.failures)
        emit(.failure, rootEpoch: rootEpoch)
    }

    func emit(
        _ kind: WorkspaceCodemapBindingEngineHookKind,
        rootEpoch: WorkspaceCodemapRootEpoch? = nil,
        artifact: CodeMapArtifactKey? = nil,
        numericValue: UInt64 = 0,
        graphIndexPhase: WorkspaceCodemapGraphIndexPhase? = nil,
        retryAfterMilliseconds: UInt64? = nil,
        publishedArtifactLookupSource: WorkspaceCodemapPublishedArtifactLookupSource? = nil,
        publishedArtifactLookupMissReason: WorkspaceCodemapPublishedArtifactLookupMissReason? = nil,
        invalidationReason: WorkspaceCodemapLiveOverlayInvalidationReason? = nil
    ) {
        hooks.event(WorkspaceCodemapBindingEngineHookEvent(
            kind: kind,
            rootEpoch: rootEpoch,
            artifactStorageDigest: artifact?.storageDigestHex,
            numericValue: numericValue,
            graphIndexPhase: graphIndexPhase,
            retryAfterMilliseconds: retryAfterMilliseconds,
            publishedArtifactLookupSource: publishedArtifactLookupSource,
            publishedArtifactLookupMissReason: publishedArtifactLookupMissReason,
            invalidationReason: invalidationReason
        ))
        #if DEBUG
            if kind.rawValue.hasPrefix("graphIndex"), let rootEpoch {
                recordGraphIndexDebugEvent(
                    kind: kind,
                    rootEpoch: rootEpoch,
                    phase: graphIndexPhase,
                    numericValue: numericValue,
                    retryAfterMilliseconds: retryAfterMilliseconds,
                    reason: graphIndexDebugReason(kind)
                )
            }
        #endif
    }
}
