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
    func submitManifestMutations(
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        mutations: [ManifestMutation],
        proof: ManifestMutationAuthority,
        retainRecordsInMemory: Bool
    ) async -> ManifestMutationSubmissionResult {
        // Only Git roots persist manifest mutations; a filesystem root never reaches this path.
        guard await manifestPublicationIsEnabled() else { return .discarded }
        guard !mutations.isEmpty,
              case var .eligible(session)? = roots[rootEpoch],
              var pipeline = session.pipelines[pipelineIdentity],
              var gitPipeline = pipeline.git,
              manifestMutationProofIsCurrent(
                  proof,
                  rootEpoch: rootEpoch,
                  session: session,
                  pipeline: pipeline
              ),
              gitPipeline.manifestRevision < UInt64.max
        else { return .durabilityFailure }
        let workItemID = UUID()
        let revision = gitPipeline.manifestRevision + 1
        let byteCount = mutations.reduce(UInt64(0)) {
            addingSaturating($0, manifestMutationByteCount($1))
        }
        if case let .graphIndex(jobID, _, origin) = proof {
            #if DEBUG
                switch origin {
                case .pageCheckpoint:
                    incrementCounter(\.graphIndexPageManifestSubmissions)
                    updateDebugManifestMeasurements(
                        rootEpoch: rootEpoch,
                        jobID: jobID,
                        origin: .page
                    ) { $0.add(\.submissionCount) }
                case .enumerationSeal:
                    incrementCounter(\.graphIndexSealManifestSubmissions)
                    updateDebugManifestMeasurements(
                        rootEpoch: rootEpoch,
                        jobID: jobID,
                        origin: .seal
                    ) { $0.add(\.submissionCount) }
                }
            #endif
            guard let nextPendingCount = graphIndexJobs[rootEpoch].flatMap({ job in
                job.id == jobID
                    ? addingChecked(job.pendingManifestMutationCount, UInt64(mutations.count))
                    : nil
            }) else {
                return .budget(WorkspaceCodemapGraphIndexBudget(
                    dimension: .queuedManifestMutationBytes,
                    attempted: .max,
                    limit: .max - 1
                ))
            }
            switch reserveGraphIndexResources(
                jobID: jobID,
                rootEpoch: rootEpoch,
                queuedManifestMutationBytes: byteCount
            ) {
            case .reserved:
                break
            case .retry:
                return .retry
            case let .budget(budget):
                return .budget(budget)
            }
            guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return .retry }
            job.pendingManifestMutationCount = nextPendingCount
            job.checkpoint = makeGraphIndexCheckpoint(job)
            graphIndexJobs[rootEpoch] = job
        } else {
            #if DEBUG
                updateDebugManifestMeasurements(
                    rootEpoch: rootEpoch,
                    jobID: nil,
                    origin: .demand
                ) { $0.add(\.submissionCount) }
            #endif
        }

        // The Git payload is extracted once and written back once below. Mutating it through the
        // `git` projection inside these loops would read, copy and reassign the record
        // dictionaries on every iteration instead of mutating the local storage in place.
        if retainRecordsInMemory {
            let currentRootCount = session.pipelines.values.reduce(0) {
                addingSaturating($0, $1.git?.manifestRecords.count ?? 0)
            }
            let currentGlobalCount = addingSaturating(
                retainedManifestRecordCount(excluding: rootEpoch),
                currentRootCount
            )
            let pendingAdoptionCount = adoptionReservations.values.reduce(0) {
                addingSaturating($0, $1.recordCount)
            }
            var retainAllowance = min(
                max(0, policy.maximumRetainedManifestRecordCountPerRoot - currentRootCount),
                max(
                    0,
                    policy.maximumRetainedManifestRecordCount -
                        addingSaturating(currentGlobalCount, pendingAdoptionCount)
                )
            )
            for mutation in mutations {
                switch mutation {
                case let .upsert(record):
                    if gitPipeline.manifestRecords[record.repositoryRelativePath] != nil ||
                        retainAllowance > 0
                    {
                        if gitPipeline.manifestRecords[record.repositoryRelativePath] == nil {
                            retainAllowance -= 1
                        }
                        gitPipeline.manifestRecords[record.repositoryRelativePath] = record
                        if record.contributionEnvelope != nil {
                            gitPipeline.automaticSelectionCandidateRecords[record.repositoryRelativePath] = record
                        }
                    }
                case let .remove(repositoryRelativePath):
                    gitPipeline.manifestRecords.removeValue(forKey: repositoryRelativePath)
                    gitPipeline.automaticSelectionCandidateRecords.removeValue(forKey: repositoryRelativePath)
                }
            }
        }
        gitPipeline.manifestRevision = revision
        gitPipeline.manifestState = .dirtyRetryRequired
        for mutation in mutations {
            gitPipeline.pendingManifestChanges[mutation.repositoryRelativePath] = PendingManifestChange(
                revision: revision,
                workItemID: workItemID,
                record: mutation.record
            )
        }
        pipeline.git = gitPipeline
        session.pipelines[pipelineIdentity] = pipeline
        roots[rootEpoch] = .eligible(session)
        let scope = PipelineScope(rootEpoch: rootEpoch, pipelineIdentity: pipelineIdentity)
        let workKey = ManifestWriterWorkKey(
            scope: scope,
            sessionID: session.id,
            pipelineSessionID: pipeline.id
        )
        let item = ManifestMutationWorkItem(
            id: workItemID,
            workKey: workKey,
            revision: revision,
            proof: proof,
            mutations: mutations,
            byteCount: byteCount
        )
        enqueueManifestWorkItem(item, namespace: gitPipeline.namespace)
        emit(.manifestRevisionQueued, rootEpoch: rootEpoch, numericValue: revision)
        await hooks.afterManifestRevisionQueuedBeforeWaiterInstall(rootEpoch, revision)
        #if DEBUG
            if case let .graphIndex(jobID, _, origin) = proof {
                switch origin {
                case .pageCheckpoint:
                    incrementCounter(\.graphIndexPageManifestWaits)
                    updateDebugManifestMeasurements(
                        rootEpoch: rootEpoch,
                        jobID: jobID,
                        origin: .page
                    ) { $0.add(\.waitCount) }
                case .enumerationSeal:
                    incrementCounter(\.graphIndexSealManifestWaits)
                    updateDebugManifestMeasurements(
                        rootEpoch: rootEpoch,
                        jobID: jobID,
                        origin: .seal
                    ) { $0.add(\.waitCount) }
                }
            } else {
                updateDebugManifestMeasurements(
                    rootEpoch: rootEpoch,
                    jobID: nil,
                    origin: .demand
                ) { $0.add(\.waitCount) }
            }
        #endif
        let completion = await waitForManifestRevision(
            scope: scope,
            revision: revision,
            workKey: workKey,
            namespace: gitPipeline.namespace
        )
        if case let .graphIndex(jobID, _, _) = proof,
           var job = graphIndexJobs[rootEpoch], job.id == jobID
        {
            job.resources = WorkspaceCodemapGraphIndexResourceAccounting(
                retainedPathBytes: job.resources.retainedPathBytes,
                retainedSourceBytes: job.resources.retainedSourceBytes,
                retainedGraphIndexBytes: job.resources.retainedGraphIndexBytes,
                stagedGraphBytes: job.resources.stagedGraphBytes,
                residentGraphBytes: job.resources.residentGraphBytes,
                queuedManifestMutationBytes: job.resources.queuedManifestMutationBytes >= byteCount
                    ? job.resources.queuedManifestMutationBytes - byteCount
                    : 0
            )
            job.pendingManifestMutationCount = job.pendingManifestMutationCount >= UInt64(mutations.count)
                ? job.pendingManifestMutationCount - UInt64(mutations.count)
                : 0
            job.checkpoint = makeGraphIndexCheckpoint(job)
            graphIndexJobs[rootEpoch] = job
        }
        return switch completion {
        case .persisted:
            .persisted
        case let .staleAuthority(observedAuthority):
            .staleAuthority(observedAuthority: observedAuthority)
        case .discarded:
            .discarded
        case .failed:
            .durabilityFailure
        }
    }

    func enqueueManifestWorkItem(
        _ item: ManifestMutationWorkItem,
        namespace: CodeMapRootManifestNamespace
    ) {
        var state = manifestWriters[namespace] ?? ManifestWriterState()
        // Admission order is the priority policy: a later session mutation must not overtake
        // an earlier graphIndex mutation. Batch compatibility may only group adjacent work.
        state.queuedWork.append(item)
        recordManifestWriterPeakQueuedItems(in: state)
        guard state.writerID == nil else {
            manifestWriters[namespace] = state
            return
        }
        // A live retry owns the next writer start. New admissions stay queued behind the
        // deferred head and tail instead of shortening the failure backoff.
        guard state.retryTask == nil else {
            manifestWriters[namespace] = state
            return
        }
        if state.deferredHeadBatch != nil || !state.deferredWork.isEmpty {
            scheduleDeferredManifestRetry(in: &state, namespace: namespace)
        } else {
            startManifestWriter(in: &state, namespace: namespace)
        }
        manifestWriters[namespace] = state
    }

    func recordManifestWriterPeakQueuedItems(in state: ManifestWriterState) {
        let queuedItemCount = state.queuedWork.count +
            state.deferredWork.count +
            (state.deferredHeadBatch?.items.count ?? 0)
        counters.manifestWriterPeakQueuedItems = max(
            counters.manifestWriterPeakQueuedItems,
            UInt64(queuedItemCount)
        )
    }

    func startManifestWriter(
        in state: inout ManifestWriterState,
        namespace: CodeMapRootManifestNamespace
    ) {
        guard !manifestPublicationDisabled, !isShuttingDown else { return }
        let writerID = UUID()
        state.writerID = writerID
        #if DEBUG
            debugManifestWriterStarted(writerID: writerID, namespace: namespace)
        #endif
        state.task = Task {
            await self.runManifestWriter(namespace: namespace, writerID: writerID)
        }
    }

    func scheduleDeferredManifestRetry(
        in state: inout ManifestWriterState,
        namespace: CodeMapRootManifestNamespace
    ) {
        guard !manifestPublicationDisabled, !isShuttingDown, state.retryTask == nil else { return }
        let retryID = UUID()
        state.retryID = retryID
        state.retryTask = Task {
            await self.retryDeferredManifestWriter(namespace: namespace, retryID: retryID)
        }
    }

    func dequeueManifestBatch(
        from writer: inout ManifestWriterState
    ) -> (batch: ManifestMutationBatch, isDeferredRetry: Bool)? {
        if let deferredHeadBatch = writer.deferredHeadBatch {
            return (deferredHeadBatch, true)
        }
        let maximumByteCount = policy.maximumQueuedGraphIndexManifestMutationByteCountPerRoot
        let items = writer.queuedWork.popBatch(
            maximumItemCount: Self.maximumManifestWriterBatchItemCount,
            maximumByteCount: maximumByteCount,
            byteCount: { $0.byteCount },
            canAppend: { first, previous, next in
                previous.revision < .max &&
                    next.revision == previous.revision + 1 &&
                    next.workKey == first.workKey &&
                    next.proof == first.proof
            }
        )
        guard let first = items.first else { return nil }
        let byteCount = items.reduce(0) { addingSaturating($0, $1.byteCount) }

        var changesByPath: [String: PendingManifestChange] = [:]
        for item in items {
            for mutation in item.mutations {
                changesByPath[mutation.repositoryRelativePath] = PendingManifestChange(
                    revision: item.revision,
                    workItemID: item.id,
                    record: mutation.record
                )
            }
        }
        return (ManifestMutationBatch(
            id: UUID(),
            workKey: first.workKey,
            proof: first.proof,
            items: items,
            highestRevision: items.last?.revision ?? first.revision,
            changesByPath: changesByPath,
            byteCount: byteCount,
            absorbedWorkItemCount: items.count
        ), false)
    }

    /// Keep the error downcast and optional projection outside the optimized async writer.
    /// Swift 6.3.2 CopyPropagation otherwise produces invalid ownership SIL for this value.
    @inline(never)
    func manifestWriterFailureDisposition(
        _ error: any Error
    ) -> ManifestWriterFailureDisposition {
        guard let failure = error as? WorkspaceCodemapObservedStaleAuthorityError,
              let observedAuthority = failure.observedPredecessorAuthority
        else {
            return ManifestWriterFailureDisposition(
                terminalObservedStaleAuthority: false,
                terminalCompletion: .failed
            )
        }
        return ManifestWriterFailureDisposition(
            terminalObservedStaleAuthority:
            observedAuthority.authorityGeneration >= failure.currentAuthorityGeneration,
            terminalCompletion: .staleAuthority(observedAuthority: observedAuthority)
        )
    }

    func runManifestWriter(
        namespace: CodeMapRootManifestNamespace,
        writerID: UUID
    ) async {
        #if DEBUG
            defer { debugManifestWriterEnded(writerID: writerID) }
        #endif
        while !Task.isCancelled {
            #if DEBUG
                debugManifestWriterPhase(writerID: writerID, phase: "checking_enabled")
                let publicationIsEnabled = await WorkspaceCodemapDebugReadContext.manifestWriterIDTaskLocal.withValue(writerID) {
                    await manifestPublicationIsEnabled()
                }
            #else
                let publicationIsEnabled = await manifestPublicationIsEnabled()
            #endif
            guard publicationIsEnabled else {
                // The setting read suspends. A cancelled predecessor must not tear down an
                // OFF-era replacement that now owns this namespace.
                guard let writer = manifestWriters[namespace], writer.writerID == writerID else { return }
                manifestWriters.removeValue(forKey: namespace)
                _ = cancelManifestWriterTasks([writer])
                return
            }
            let batch: ManifestMutationBatch
            #if DEBUG
                let debugDeferredRetry: Bool
            #endif
            do {
                guard var writer = manifestWriters[namespace], writer.writerID == writerID else { return }
                guard let dequeued = dequeueManifestBatch(from: &writer) else {
                    let orphaned = Array(writer.waitersByWorkKey.values.joined())
                    writer.waitersByWorkKey.removeAll()
                    writer.waiterWorkKeyByID.removeAll()
                    writer.writerID = nil
                    writer.task = nil
                    writer.inFlightBatch = nil
                    storeManifestWriterState(writer, namespace: namespace)
                    for waiter in orphaned {
                        waiter.continuation.resume(returning: .failed)
                    }
                    return
                }
                batch = dequeued.batch
                #if DEBUG
                    debugDeferredRetry = dequeued.isDeferredRetry
                #endif
                writer.inFlightBatch = batch
                #if DEBUG
                    debugManifestWriterPhase(writerID: writerID, phase: "validating", batch: batch)
                #endif
                manifestWriters[namespace] = writer
                if dequeued.isDeferredRetry {
                    incrementCounter(\.manifestWriteRetries)
                } else {
                    incrementCounter(\.manifestWriteBatches)
                    addToCounter(\.manifestWriteItems, UInt64(batch.absorbedWorkItemCount))
                    addToCounter(\.manifestWriteBatchBytes, batch.byteCount)
                    if batch.absorbedWorkItemCount > 1 {
                        addToCounter(\.manifestWriteCoalescedItems, UInt64(batch.absorbedWorkItemCount - 1))
                    }
                }
            }
            let workKey = batch.workKey
            let scope = workKey.scope
            guard case let .eligible(initialSession)? = roots[scope.rootEpoch],
                  initialSession.id == workKey.sessionID,
                  let initialPipeline = initialSession.pipelines[scope.pipelineIdentity],
                  let initialGitPipeline = initialPipeline.git,
                  initialPipeline.id == workKey.pipelineSessionID,
                  initialGitPipeline.namespace == namespace,
                  manifestMutationProofIsCurrent(
                      batch.proof,
                      rootEpoch: scope.rootEpoch,
                      session: initialSession,
                      pipeline: initialPipeline
                  )
            else {
                discardManifestBatch(batch, namespace: namespace, writerID: writerID)
                continue
            }
            var session = initialSession
            var pipeline = initialPipeline
            var gitPipeline = initialGitPipeline
            if batch.highestRevision <= gitPipeline.persistedManifestRevision {
                guard var currentWriter = currentManifestWriterState(
                    namespace: namespace,
                    writerID: writerID,
                    batchID: batch.id
                ) else { return }
                currentWriter.inFlightBatch = nil
                if currentWriter.deferredHeadBatch?.id == batch.id {
                    currentWriter.deferredHeadBatch = nil
                    currentWriter.deferredFailureCount = 0
                }
                let completed = detachManifestWaiters(
                    from: &currentWriter,
                    workKey: workKey,
                    revision: batch.highestRevision
                )
                storeManifestWriterState(currentWriter, namespace: namespace)
                for waiter in completed {
                    waiter.continuation.resume(returning: .persisted)
                }
                continue
            }
            if case let .graphIndex(_, generation, _) = batch.proof {
                let tokenDisposition = await catalogClient.revalidateGraphIndexCatalogToken(
                    scope.rootEpoch,
                    generation.catalogToken
                )
                guard currentManifestWriterState(
                    namespace: namespace,
                    writerID: writerID,
                    batchID: batch.id
                ) != nil else { return }
                guard tokenDisposition == .current,
                      case let .eligible(revalidated)? = roots[scope.rootEpoch],
                      revalidated.id == session.id,
                      let revalidatedPipeline = revalidated.pipelines[scope.pipelineIdentity],
                      let revalidatedGitPipeline = revalidatedPipeline.git,
                      revalidatedPipeline.id == pipeline.id,
                      manifestMutationProofIsCurrent(
                          batch.proof,
                          rootEpoch: scope.rootEpoch,
                          session: revalidated,
                          pipeline: revalidatedPipeline
                      )
                else {
                    discardManifestBatch(batch, namespace: namespace, writerID: writerID)
                    continue
                }
                session = revalidated
                pipeline = revalidatedPipeline
                gitPipeline = revalidatedGitPipeline
            }
            let sessionID = session.id
            let pipelineSessionID = pipeline.id
            let revision = batch.highestRevision
            var changes = batch.changesByPath
            for (path, change) in gitPipeline.pendingManifestChanges where change.revision <= revision {
                if (changes[path]?.revision ?? 0) <= change.revision {
                    changes[path] = change
                }
            }
            let upserts = changes.values.compactMap(\.record)
            let removals = Set(changes.compactMap { path, change in
                change.record == nil ? path : nil
            })
            #if DEBUG
                let debugMutationByteCount = changes.reduce(UInt64(0)) { partial, element in
                    let mutation: ManifestMutation = if let record = element.value.record {
                        .upsert(record)
                    } else {
                        .remove(repositoryRelativePath: element.key)
                    }
                    return addingSaturating(partial, manifestMutationByteCount(mutation))
                }
                var manifestAttemptStartedUptimeNanoseconds: UInt64?
                var manifestAttemptCompletedUptimeNanoseconds: UInt64?
            #endif
            do {
                #if DEBUG
                    manifestAttemptStartedUptimeNanoseconds = uptimeNanoseconds()
                #endif
                guard let writerSession = session.manifest.writerSession else {
                    discardManifestBatch(batch, namespace: namespace, writerID: writerID)
                    continue
                }
                #if DEBUG
                    debugManifestWriterPhase(writerID: writerID, phase: "claiming_authority")
                #endif
                let claimedWriterAuthority = await runtime.manifestStore.claimManifestWriterAuthority(
                    namespace: namespace,
                    authority: gitPipeline.authority,
                    writerSession: writerSession
                )
                guard currentManifestWriterState(
                    namespace: namespace,
                    writerID: writerID,
                    batchID: batch.id
                ) != nil else { return }
                guard let writerAuthority = claimedWriterAuthority else {
                    throw CodeMapRootManifestStoreError.staleWriterAuthority
                }
                guard case let .eligible(afterAuthority)? = roots[scope.rootEpoch],
                      afterAuthority.id == sessionID,
                      let afterAuthorityPipeline = afterAuthority.pipelines[scope.pipelineIdentity],
                      afterAuthorityPipeline.id == pipelineSessionID,
                      manifestMutationProofIsCurrent(
                          batch.proof,
                          rootEpoch: scope.rootEpoch,
                          session: afterAuthority,
                          pipeline: afterAuthorityPipeline
                      )
                else {
                    discardManifestBatch(batch, namespace: namespace, writerID: writerID)
                    continue
                }
                #if DEBUG
                    await hooks.beforeManifestStoreWrite(scope.rootEpoch)
                #endif
                #if DEBUG
                    debugManifestWriterPhase(writerID: writerID, phase: "awaiting_publication")
                    let debugContext = DebugManifestStoreAttemptContext(
                        rootEpoch: scope.rootEpoch,
                        proof: batch.proof,
                        deferredRetry: debugDeferredRetry,
                        mutationByteCount: debugMutationByteCount
                    )
                    let result = try await Self.debugManifestStoreAttemptContextTaskLocal.withValue(
                        debugContext
                    ) {
                        try await mergeManifestChanges(
                            namespace: namespace,
                            authority: gitPipeline.authority,
                            writerAuthority: writerAuthority,
                            previouslyObservedAuthority: gitPipeline.previouslyObservedManifestAuthority,
                            upserts: upserts,
                            removals: removals
                        )
                    }
                #else
                    let result = try await mergeManifestChanges(
                        namespace: namespace,
                        authority: gitPipeline.authority,
                        writerAuthority: writerAuthority,
                        previouslyObservedAuthority: gitPipeline.previouslyObservedManifestAuthority,
                        upserts: upserts,
                        removals: removals
                    )
                #endif
                #if DEBUG
                    debugManifestWriterPhase(writerID: writerID, phase: "completing")
                    manifestAttemptCompletedUptimeNanoseconds = uptimeNanoseconds()
                    if case let .graphIndex(_, _, origin) = batch.proof {
                        switch origin {
                        case .pageCheckpoint:
                            incrementCounter(\.graphIndexPageManifestWrites)
                        case .enumerationSeal:
                            incrementCounter(\.graphIndexSealManifestWrites)
                        }
                    }
                #endif
                guard currentManifestWriterState(
                    namespace: namespace,
                    writerID: writerID,
                    batchID: batch.id
                ) != nil else { return }
                await hooks.afterManifestStoreWriteBeforeCompletion(scope.rootEpoch)
                guard var currentWriter = currentManifestWriterState(
                    namespace: namespace,
                    writerID: writerID,
                    batchID: batch.id
                ) else { return }
                currentWriter.inFlightBatch = nil
                if currentWriter.deferredHeadBatch?.id == batch.id {
                    currentWriter.deferredHeadBatch = nil
                    currentWriter.deferredFailureCount = 0
                }
                let completed = detachManifestWaiters(
                    from: &currentWriter,
                    workKey: workKey,
                    revision: revision
                )
                if case var .eligible(current)? = roots[scope.rootEpoch],
                   current.id == sessionID,
                   var currentPipeline = current.pipelines[scope.pipelineIdentity],
                   var currentGitPipeline = currentPipeline.git,
                   currentPipeline.id == pipelineSessionID,
                   currentGitPipeline.namespace == namespace
                {
                    if let observedPredecessorAuthority = result.observedPredecessorAuthority {
                        currentGitPipeline.previouslyObservedManifestAuthority = observedPredecessorAuthority
                    }
                    for (path, change) in changes
                        where currentGitPipeline.pendingManifestChanges[path]?.revision == change.revision
                    {
                        currentGitPipeline.pendingManifestChanges.removeValue(forKey: path)
                    }
                    currentGitPipeline.persistedManifestRevision = max(
                        currentGitPipeline.persistedManifestRevision,
                        revision
                    )
                    if currentGitPipeline.pendingManifestChanges.isEmpty,
                       currentGitPipeline.manifestRevision == revision
                    {
                        currentGitPipeline.manifestState = .clean(
                            generation: manifestGeneration(result.writeResult)
                        )
                    } else {
                        currentGitPipeline.manifestState = .dirtyRetryRequired
                    }
                    currentPipeline.git = currentGitPipeline
                    current.pipelines[scope.pipelineIdentity] = currentPipeline
                    roots[scope.rootEpoch] = .eligible(current)
                }
                storeManifestWriterState(currentWriter, namespace: namespace)
                incrementCounter(\.manifestWrites)
                #if DEBUG
                    let attemptCompletedUptimeNanoseconds = manifestAttemptCompletedUptimeNanoseconds
                        ?? manifestAttemptStartedUptimeNanoseconds
                        ?? uptimeNanoseconds()
                    recordManifestWriteDebugEvent(
                        kind: .manifestWrite,
                        rootEpoch: scope.rootEpoch,
                        currentAuthorityGeneration: gitPipeline.authority.authorityGeneration,
                        observedPredecessorAuthorityGeneration:
                        result.observedPredecessorAuthority?.authorityGeneration,
                        attemptStartedUptimeNanoseconds:
                        manifestAttemptStartedUptimeNanoseconds ?? attemptCompletedUptimeNanoseconds,
                        attemptCompletedUptimeNanoseconds: attemptCompletedUptimeNanoseconds,
                        failure: nil
                    )
                #endif
                for waiter in completed {
                    waiter.continuation.resume(returning: .persisted)
                }
            } catch {
                #if DEBUG
                    manifestAttemptCompletedUptimeNanoseconds = uptimeNanoseconds()
                #endif
                let failureDisposition = manifestWriterFailureDisposition(error)
                guard var currentWriter = currentManifestWriterState(
                    namespace: namespace,
                    writerID: writerID,
                    batchID: batch.id
                ) else { return }
                currentWriter.inFlightBatch = nil
                if currentWriter.deferredHeadBatch?.id == batch.id {
                    currentWriter.deferredFailureCount += 1
                } else {
                    currentWriter.deferredHeadBatch = batch
                    currentWriter.deferredFailureCount = 1
                }
                currentWriter.deferredWork.append(contentsOf: currentWriter.queuedWork.drain())
                recordManifestWriterPeakQueuedItems(in: currentWriter)
                if failureDisposition.terminalObservedStaleAuthority ||
                    currentWriter.deferredFailureCount >= Self.maximumManifestWriterDeferredAttempts,
                    let exhaustedHead = currentWriter.deferredHeadBatch
                {
                    currentWriter.deferredHeadBatch = nil
                    currentWriter.deferredFailureCount = 0
                    discardManifestWorkItems(
                        exhaustedHead.items,
                        from: &currentWriter,
                        terminalWaiterRevision: exhaustedHead.highestRevision,
                        terminalCompletion: failureDisposition.terminalCompletion
                    )
                }
                shedNewestDeferredManifestWorkIfNeeded(from: &currentWriter)
                currentWriter.writerID = nil
                currentWriter.task = nil
                if currentWriter.deferredHeadBatch != nil ||
                    !currentWriter.deferredWork.isEmpty ||
                    !currentWriter.queuedWork.isEmpty
                {
                    scheduleDeferredManifestRetry(in: &currentWriter, namespace: namespace)
                }
                storeManifestWriterState(currentWriter, namespace: namespace)
                incrementCounter(\.manifestFailures)
                #if DEBUG
                    let attemptCompletedUptimeNanoseconds = manifestAttemptCompletedUptimeNanoseconds
                        ?? manifestAttemptStartedUptimeNanoseconds
                        ?? uptimeNanoseconds()
                    let classified = WorkspaceCodemapManifestFailureClassifier.classify(error)
                    let failure = WorkspaceCodemapManifestFailureDiagnostic(
                        reason: classified.reason,
                        operation: classified.operation,
                        currentAuthorityGeneration: classified.currentAuthorityGeneration
                            ?? gitPipeline.authority.authorityGeneration,
                        observedPredecessorAuthorityGeneration:
                        classified.observedPredecessorAuthorityGeneration
                            ?? gitPipeline.previouslyObservedManifestAuthority?.authorityGeneration,
                        attemptStartedUptimeNanoseconds:
                        manifestAttemptStartedUptimeNanoseconds ?? attemptCompletedUptimeNanoseconds,
                        attemptCompletedUptimeNanoseconds: attemptCompletedUptimeNanoseconds,
                        attemptDurationNanoseconds: elapsedNanoseconds(
                            from: manifestAttemptStartedUptimeNanoseconds ?? attemptCompletedUptimeNanoseconds,
                            to: attemptCompletedUptimeNanoseconds
                        )
                    )
                    recordManifestWriteDebugEvent(
                        kind: .manifestFailure,
                        rootEpoch: scope.rootEpoch,
                        currentAuthorityGeneration: failure.currentAuthorityGeneration
                            ?? gitPipeline.authority.authorityGeneration,
                        observedPredecessorAuthorityGeneration:
                        failure.observedPredecessorAuthorityGeneration,
                        attemptStartedUptimeNanoseconds: failure.attemptStartedUptimeNanoseconds,
                        attemptCompletedUptimeNanoseconds: attemptCompletedUptimeNanoseconds,
                        failure: failure
                    )
                #endif
                emit(.manifestFailure, rootEpoch: scope.rootEpoch)
                return
            }
        }
    }

    func retryDeferredManifestWriter(
        namespace: CodeMapRootManifestNamespace,
        retryID: UUID
    ) async {
        do {
            try await manifestWriterRetryWaiter.sleep(
                .milliseconds(policy.manifestWriterDeferredRetryMilliseconds)
            )
        } catch {
            // Production Task.sleep cancellation is paired with writer teardown. An injected
            // waiter may fail independently; only actual task cancellation suppresses resume.
            guard !Task.isCancelled else { return }
        }
        guard !Task.isCancelled else { return }
        resumeDeferredManifestWriter(namespace: namespace, retryID: retryID)
    }

    func resumeDeferredManifestWriter(
        namespace: CodeMapRootManifestNamespace,
        retryID: UUID
    ) {
        guard var state = manifestWriters[namespace],
              state.writerID == nil,
              state.retryID == retryID
        else { return }
        state.retryTask = nil
        state.retryID = nil
        if !state.deferredWork.isEmpty {
            state.queuedWork.prepend(contentsOf: state.deferredWork)
            state.deferredWork.removeAll(keepingCapacity: false)
            recordManifestWriterPeakQueuedItems(in: state)
        }
        guard state.deferredHeadBatch != nil || !state.queuedWork.isEmpty else {
            storeManifestWriterState(state, namespace: namespace)
            return
        }
        startManifestWriter(in: &state, namespace: namespace)
        manifestWriters[namespace] = state
    }

    func discardManifestBatch(
        _ batch: ManifestMutationBatch,
        namespace: CodeMapRootManifestNamespace,
        writerID: UUID
    ) {
        guard var writer = manifestWriters[namespace], writer.writerID == writerID else { return }
        let workKey = batch.workKey
        let workItemIDs = Set(batch.items.map(\.id))
        let detached = detachManifestWaiters(
            from: &writer,
            workKey: workKey,
            revision: batch.highestRevision
        )
        if writer.inFlightBatch?.id == batch.id {
            writer.inFlightBatch = nil
        }
        if writer.deferredHeadBatch?.id == batch.id {
            writer.deferredHeadBatch = nil
            writer.deferredFailureCount = 0
        }
        if case var .eligible(session)? = roots[workKey.scope.rootEpoch],
           session.id == workKey.sessionID,
           var pipeline = session.pipelines[workKey.scope.pipelineIdentity],
           var gitPipeline = pipeline.git,
           pipeline.id == workKey.pipelineSessionID
        {
            for (path, change) in gitPipeline.pendingManifestChanges
                where workItemIDs.contains(change.workItemID)
            {
                gitPipeline.pendingManifestChanges.removeValue(forKey: path)
            }
            if !gitPipeline.pendingManifestChanges.isEmpty {
                gitPipeline.manifestState = .dirtyRetryRequired
            }
            pipeline.git = gitPipeline
            session.pipelines[workKey.scope.pipelineIdentity] = pipeline
            roots[workKey.scope.rootEpoch] = .eligible(session)
        }
        storeManifestWriterState(writer, namespace: namespace)
        for waiter in detached {
            waiter.continuation.resume(returning: .discarded)
        }
    }

    func shedNewestDeferredManifestWorkIfNeeded(
        from state: inout ManifestWriterState
    ) {
        let protectedHeadCount = state.deferredHeadBatch?.items.count ?? 0
        let maximumTailCount = max(
            0,
            policy.maximumManifestWriterDeferredItemCount - protectedHeadCount
        )
        guard state.deferredWork.count > maximumTailCount else { return }
        // Preserve the stable failed batch and the oldest admitted tail. The head is already
        // bounded by the batch limit, so a policy cap below that limit may be exceeded only
        // by that single contiguous batch.
        let excess = state.deferredWork.count - maximumTailCount
        let shed = Array(state.deferredWork.suffix(excess))
        state.deferredWork.removeLast(excess)
        discardManifestWorkItems(shed, from: &state)
    }

    func discardManifestWorkItems(
        _ workItems: [ManifestMutationWorkItem],
        from state: inout ManifestWriterState,
        terminalWaiterRevision: UInt64? = nil,
        terminalCompletion: ManifestRevisionCompletion = .discarded
    ) {
        guard !workItems.isEmpty else { return }
        var byWorkKey: [
            ManifestWriterWorkKey: (revisions: Set<UInt64>, workItemIDs: Set<UUID>)
        ] = [:]
        for item in workItems {
            let entry = byWorkKey[
                item.workKey,
                default: (revisions: Set<UInt64>(), workItemIDs: Set<UUID>())
            ]
            byWorkKey[item.workKey] = (
                revisions: entry.revisions.union([item.revision]),
                workItemIDs: entry.workItemIDs.union([item.id])
            )
        }
        for (workKey, entry) in byWorkKey {
            let detached: [ManifestWriteWaiter] = if let terminalWaiterRevision {
                detachManifestWaiters(
                    from: &state,
                    workKey: workKey,
                    revision: terminalWaiterRevision
                )
            } else {
                // Capacity shedding rejects only the newest exact revisions. A through-revision
                // sweep here would incorrectly fail retained older admissions.
                detachManifestWaiters(
                    from: &state,
                    workKey: workKey,
                    revisions: entry.revisions
                )
            }
            for waiter in detached {
                waiter.continuation.resume(returning: terminalCompletion)
            }
            guard case var .eligible(session)? = roots[workKey.scope.rootEpoch],
                  session.id == workKey.sessionID,
                  var pipeline = session.pipelines[workKey.scope.pipelineIdentity],
                  var gitPipeline = pipeline.git,
                  pipeline.id == workKey.pipelineSessionID
            else { continue }
            // Extracted once so the pending-change dictionary is mutated in place rather than
            // copied through the projection on every discarded mutation.
            var didRemove = false
            for item in workItems where item.workKey == workKey {
                for mutation in item.mutations {
                    if gitPipeline.pendingManifestChanges[mutation.repositoryRelativePath]?.workItemID == item.id {
                        gitPipeline.pendingManifestChanges.removeValue(forKey: mutation.repositoryRelativePath)
                        didRemove = true
                    }
                }
            }
            if didRemove {
                // Abandonment is never equivalent to durability. Keep the live session dirty
                // even when the discarded newest mutation owned the only pending path entry.
                gitPipeline.manifestState = .dirtyRetryRequired
            }
            pipeline.git = gitPipeline
            session.pipelines[workKey.scope.pipelineIdentity] = pipeline
            roots[workKey.scope.rootEpoch] = .eligible(session)
        }
    }

    func currentManifestWriterState(
        namespace: CodeMapRootManifestNamespace,
        writerID: UUID,
        batchID: UUID
    ) -> ManifestWriterState? {
        guard let state = manifestWriters[namespace],
              state.writerID == writerID,
              state.inFlightBatch?.id == batchID
        else { return nil }
        return state
    }

    func detachManifestWaiters(
        from writer: inout ManifestWriterState,
        workKey: ManifestWriterWorkKey,
        revision: UInt64
    ) -> [ManifestWriteWaiter] {
        guard let waiters = writer.waitersByWorkKey[workKey] else { return [] }
        var detached: [ManifestWriteWaiter] = []
        var retained: [ManifestWriteWaiter] = []
        detached.reserveCapacity(waiters.count)
        retained.reserveCapacity(waiters.count)
        for waiter in waiters {
            if waiter.revision <= revision {
                detached.append(waiter)
            } else {
                retained.append(waiter)
            }
        }
        if retained.isEmpty {
            writer.waitersByWorkKey.removeValue(forKey: workKey)
        } else {
            writer.waitersByWorkKey[workKey] = retained
        }
        for waiter in detached {
            writer.waiterWorkKeyByID.removeValue(forKey: waiter.id)
        }
        return detached
    }

    func detachManifestWaiters(
        from writer: inout ManifestWriterState,
        workKey: ManifestWriterWorkKey,
        revisions: Set<UInt64>
    ) -> [ManifestWriteWaiter] {
        guard !revisions.isEmpty,
              let waiters = writer.waitersByWorkKey[workKey]
        else { return [] }
        var detached: [ManifestWriteWaiter] = []
        var retained: [ManifestWriteWaiter] = []
        detached.reserveCapacity(waiters.count)
        retained.reserveCapacity(waiters.count)
        for waiter in waiters {
            if revisions.contains(waiter.revision) {
                detached.append(waiter)
            } else {
                retained.append(waiter)
            }
        }
        if retained.isEmpty {
            writer.waitersByWorkKey.removeValue(forKey: workKey)
        } else {
            writer.waitersByWorkKey[workKey] = retained
        }
        for waiter in detached {
            writer.waiterWorkKeyByID.removeValue(forKey: waiter.id)
        }
        return detached
    }

    func storeManifestWriterState(
        _ state: ManifestWriterState,
        namespace: CodeMapRootManifestNamespace
    ) {
        if state.writerID == nil,
           state.task == nil,
           state.retryTask == nil,
           state.retryID == nil,
           state.queuedWork.isEmpty,
           state.deferredHeadBatch == nil,
           state.deferredWork.isEmpty,
           state.inFlightBatch == nil,
           state.waitersByWorkKey.isEmpty,
           state.waiterWorkKeyByID.isEmpty
        {
            manifestWriters.removeValue(forKey: namespace)
        } else {
            manifestWriters[namespace] = state
        }
    }

    func manifestMutationProofIsCurrent(
        _ proof: ManifestMutationAuthority,
        rootEpoch: WorkspaceCodemapRootEpoch,
        session: Session,
        pipeline: PipelineSession
    ) -> Bool {
        switch proof {
        case let .session(invalidationGeneration):
            return session.capability.rootEpoch == rootEpoch &&
                session.invalidationGeneration == invalidationGeneration
        case let .graphIndex(jobID, generation, _):
            guard let job = graphIndexJobs[rootEpoch],
                  job.id == jobID,
                  graphIndexJobIsCurrent(job),
                  job.generation == generation,
                  pipeline.pipelineIdentity == pipeline.git?.namespace.pipelineIdentity
            else { return false }
            return true
        }
    }

    func manifestMutationByteCount(_ mutation: ManifestMutation) -> UInt64 {
        switch mutation {
        case let .remove(repositoryRelativePath):
            return addingSaturating(64, UInt64(repositoryRelativePath.utf8.count))
        case let .upsert(record):
            var bytes = addingSaturating(256, UInt64(record.repositoryRelativePath.utf8.count))
            bytes = addingSaturating(bytes, UInt64(record.locatorIdentity.canonicalBytes.count))
            bytes = addingSaturating(bytes, UInt64(record.artifactKey.canonicalBytes.count))
            if let envelope = record.contributionEnvelope {
                for name in envelope.sortedUniqueDefinitions {
                    bytes = addingSaturating(bytes, UInt64(name.utf8.count + 8))
                }
                for name in envelope.sortedUniqueReferences {
                    bytes = addingSaturating(bytes, UInt64(name.utf8.count + 8))
                }
            }
            return bytes
        }
    }

    func boundedManifestMutationBatches(
        _ mutations: [ManifestMutation]
    ) -> [[ManifestMutation]] {
        var batches: [[ManifestMutation]] = []
        var batch: [ManifestMutation] = []
        var batchBytes: UInt64 = 0
        let limit = policy.maximumQueuedGraphIndexManifestMutationByteCountPerRoot
        for mutation in mutations {
            let bytes = manifestMutationByteCount(mutation)
            if !batch.isEmpty, addingSaturating(batchBytes, bytes) > limit {
                batches.append(batch)
                batch = []
                batchBytes = 0
            }
            batch.append(mutation)
            batchBytes = addingSaturating(batchBytes, bytes)
        }
        if !batch.isEmpty {
            batches.append(batch)
        }
        return batches
    }

    #if DEBUG
        func debugManifestMeasurementIdentity(
            _ context: DebugManifestStoreAttemptContext
        ) -> (
            origin: WorkspaceCodemapManifestMeasurementOrigin,
            jobID: UUID?
        ) {
            switch context.proof {
            case .session:
                (.demand, nil)
            case let .graphIndex(jobID, _, submissionOrigin):
                switch submissionOrigin {
                case .pageCheckpoint:
                    (.page, jobID)
                case .enumerationSeal:
                    (.seal, jobID)
                }
            }
        }

        func debugMergeCurrentManifest(
            namespace: CodeMapRootManifestNamespace,
            authority: CodeMapRootManifestAuthority,
            writerAuthority: CodeMapRootManifestWriterAuthorityToken,
            replacingPreviouslyObservedAuthority predecessor: CodeMapRootManifestAuthority?,
            upserting records: [CodeMapRootManifestRecord],
            removing repositoryRelativePaths: Set<String>,
            debugContext: DebugManifestStoreAttemptContext,
            retryKind: WorkspaceCodemapManifestMeasurementRetryKind,
            mutationByteCount: UInt64
        ) async throws -> CodeMapRootManifestWriteResult {
            let operationID = UUID()
            do {
                let result = try await runtime.manifestStore.mergeCurrentManifestDebug(
                    namespace: namespace,
                    authority: authority,
                    writerAuthority: writerAuthority,
                    replacingPreviouslyObservedAuthority: predecessor,
                    upserting: records,
                    removing: repositoryRelativePaths,
                    lastAccessEpochSeconds: accessEpochSeconds(),
                    operationID: operationID
                )
                if let attempt = await runtime.manifestStore.takeDebugPublicationAttempt(
                    operationID: operationID
                ) {
                    let identity = debugManifestMeasurementIdentity(debugContext)
                    recordManifestStoreAttemptDebugEvent(
                        rootEpoch: debugContext.rootEpoch,
                        jobID: identity.jobID,
                        origin: identity.origin,
                        retryKind: retryKind,
                        mutationByteCount: mutationByteCount,
                        attempt: attempt,
                        succeeded: attempt.succeeded
                    )
                }
                return result
            } catch {
                if let attempt = await runtime.manifestStore.takeDebugPublicationAttempt(
                    operationID: operationID
                ) {
                    let identity = debugManifestMeasurementIdentity(debugContext)
                    recordManifestStoreAttemptDebugEvent(
                        rootEpoch: debugContext.rootEpoch,
                        jobID: identity.jobID,
                        origin: identity.origin,
                        retryKind: retryKind,
                        mutationByteCount: mutationByteCount,
                        attempt: attempt,
                        succeeded: attempt.succeeded
                    )
                }
                throw error
            }
        }
    #endif
}
