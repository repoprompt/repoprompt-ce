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
    // MARK: - GraphIndex build

    func runGraphIndex(
        jobID: UUID,
        workerID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        var completionReason = WorkspaceCodemapGraphIndexWorkerCompletionReason.cancelled
        defer {
            finishGraphIndexWorker(
                jobID: jobID,
                workerID: workerID,
                rootEpoch: rootEpoch,
                reason: completionReason
            )
        }
        guard updateGraphIndexPhase(jobID: jobID, rootEpoch: rootEpoch, phase: .waitingForAdmission) else {
            completionReason = .currentnessLost
            return
        }
        incrementCounter(\.graphIndexRunsStarted)
        guard await manifestPublicationIsEnabled() else { return }
        emit(.graphIndexRunStarted, rootEpoch: rootEpoch, graphIndexPhase: .waitingForAdmission)

        while !Task.isCancelled {
            guard await awaitGraphIndexAdmission(jobID: jobID, rootEpoch: rootEpoch) else {
                completionReason = Task.isCancelled
                    ? .cancelled
                    : (
                        currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) == nil
                            ? .currentnessLost
                            : .admissionUnavailable
                    )
                return
            }
            let batchStarted = DispatchTime.now().uptimeNanoseconds
            let result = await processGraphIndexBatch(jobID: jobID, rootEpoch: rootEpoch)
            recordGraphIndexBatchTiming(
                jobID: jobID,
                rootEpoch: rootEpoch,
                startedUptimeNanoseconds: batchStarted
            )
            releaseGraphIndexAdmission(jobID: jobID, rootEpoch: rootEpoch)
            switch result {
            case .checkpointed:
                guard updateGraphIndexPhase(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    phase: .waitingForAdmission
                ) else {
                    completionReason = .checkpointTransitionRejected
                    return
                }
            case .restartGeneration:
                guard resetGraphIndexForLatestGeneration(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    recordSupersession: true
                ) else {
                    completionReason = .generationResetRejected
                    return
                }
            case let .restartPage(failure):
                guard resetGraphIndexForLatestGeneration(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    recordSupersession: false
                ) else {
                    completionReason = .generationResetRejected
                    return
                }
                guard await waitForGraphIndexRetry(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    failure: failure
                ) else {
                    completionReason = Task.isCancelled ? .cancelled : (
                        graphIndexJobs[rootEpoch]?.phase == .retryExhausted ? .retryExhausted : .retryCancelled
                    )
                    return
                }
                guard updateGraphIndexPhase(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    phase: .waitingForAdmission
                ) else {
                    completionReason = .checkpointTransitionRejected
                    return
                }
            case .complete:
                await persistGraphIndexManifestSeal(jobID: jobID, rootEpoch: rootEpoch)
                logGraphIndexCompletion(jobID: jobID, rootEpoch: rootEpoch)
                completionReason = .complete
                return
            case .budgetLimited:
                completionReason = .budgetLimited
                return
            case .cancelled:
                completionReason = Task.isCancelled ? .cancelled : .currentnessLost
                return
            case .superseded:
                completionReason = .superseded
                return
            case let .retry(failure):
                guard await waitForGraphIndexRetry(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    failure: failure
                ) else {
                    completionReason = Task.isCancelled ? .cancelled : (
                        graphIndexJobs[rootEpoch]?.phase == .retryExhausted ? .retryExhausted : .retryCancelled
                    )
                    return
                }
                guard updateGraphIndexPhase(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    phase: .waitingForAdmission
                ) else {
                    completionReason = .checkpointTransitionRejected
                    return
                }
            }
        }
        completionReason = .cancelled
    }

    /// Folds one batch's wall time and published-slot count into the job's diagnostics.
    func recordGraphIndexBatchTiming(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        startedUptimeNanoseconds started: UInt64
    ) {
        let finished = DispatchTime.now().uptimeNanoseconds
        let duration = finished >= started ? finished - started : 0
        addToCounter(\.graphIndexBatchNanoseconds, duration)
        guard graphIndexJobs[rootEpoch]?.id == jobID else { return }
        graphIndexJobs[rootEpoch]?.recordBatch(durationNanoseconds: duration)
    }

    func logGraphIndexCompletion(jobID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard let job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        let timing = job.batchTiming
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedMilliseconds = now >= job.scheduledUptimeNanoseconds
            ? (now - job.scheduledUptimeNanoseconds) / 1_000_000
            : 0
        Self.graphIndexLogger.info(
            """
            graph index complete: candidates=\(job.progress.counts.processedCandidateCount, privacy: .public) \
            batches=\(timing.batchCount, privacy: .public) \
            published_slots=\(timing.publishedSlotCount, privacy: .public) \
            batch_total_ms=\(timing.totalBatchDurationNanoseconds / 1_000_000, privacy: .public) \
            batch_max_ms=\(timing.maximumBatchDurationNanoseconds / 1_000_000, privacy: .public) \
            batch_last_ms=\(timing.lastBatchDurationNanoseconds / 1_000_000, privacy: .public) \
            publish_total_ms=\(timing.totalPublishDurationNanoseconds / 1_000_000, privacy: .public) \
            elapsed_ms=\(elapsedMilliseconds, privacy: .public)
            """
        )
    }

    /// Logged above info level so the reason outlives the in-memory log buffer.
    func logGraphIndexStop(_ job: GraphIndexJob, failure: WorkspaceCodemapGraphIndexFailure) {
        Self.graphIndexLogger.error(
            """
            graph index stopped: cause=\(failure.cause.rawValue, privacy: .public) \
            retries=\(job.retryAttempt, privacy: .public) \
            processed=\(job.progress.counts.processedCandidateCount, privacy: .public) \
            root=\(job.rootEpoch.rootID.uuidString, privacy: .public) \
            file=\(failure.standardizedRelativePath ?? "", privacy: .private)
            """
        )
    }

    func awaitGraphIndexAdmission(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> Bool {
        guard let job = graphIndexJobs[rootEpoch], job.id == jobID, graphIndexJobIsCurrent(job) else {
            return false
        }
        if job.isActiveBatch {
            return true
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled,
                      var current = graphIndexJobs[rootEpoch],
                      current.id == jobID,
                      graphIndexJobIsCurrent(current)
                else {
                    continuation.resume(returning: false)
                    return
                }
                if current.isQueuedForAdmission {
                    continuation.resume(returning: false)
                    return
                }
                if nextGraphIndexQueueOrdinal == .max {
                    renumberGraphIndexAdmissionQueue()
                }
                let ordinal = nextGraphIndexQueueOrdinal
                nextGraphIndexQueueOrdinal = addingChecked(nextGraphIndexQueueOrdinal, 1) ?? .max
                let queuedUptimeNanoseconds = uptimeNanoseconds()
                current.isQueuedForAdmission = true
                current.phase = .waitingForAdmission
                current.admissionWaitStartUptimeNanoseconds = queuedUptimeNanoseconds
                current.phaseEnteredUptimeNanoseconds = queuedUptimeNanoseconds
                graphIndexJobs[rootEpoch] = current
                graphIndexAdmissionQueue.append(GraphIndexAdmissionWaiter(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    enqueueOrdinal: ordinal,
                    rootOvertakeRecorded: false,
                    explicitOvertakeRecorded: false,
                    continuation: continuation
                ))
                #if DEBUG
                    debugGraphIndexAdmissionEnqueuedAtNanoseconds[jobID] = DispatchTime.now().uptimeNanoseconds
                #endif
                incrementCounter(\.graphIndexBatchesQueued)
                emit(.graphIndexBatchQueued, rootEpoch: rootEpoch, graphIndexPhase: .waitingForAdmission)
                scheduleGraphIndexAdmissions()
            }
        } onCancel: {
            Task { await self.cancelGraphIndexAdmission(jobID: jobID) }
        }
    }

    func scheduleGraphIndexAdmissions() {
        guard !isShuttingDown, !graphIndexAdmissionQueue.isEmpty else { return }
        let demandForeground = activeRequests.values.contains { $0.demand.priority == .demand } ||
            queuedRequests.values.contains { $0.demand.priority == .demand }
        let explicitForeground = activeRequests.values.contains { $0.demand.priority == .explicit } ||
            queuedRequests.values.contains { $0.demand.priority == .explicit }
        if demandForeground || explicitForeground {
            for index in graphIndexAdmissionQueue.indices {
                let rootEpoch = graphIndexAdmissionQueue[index].rootEpoch
                if demandForeground, !graphIndexAdmissionQueue[index].rootOvertakeRecorded {
                    graphIndexAdmissionQueue[index].rootOvertakeRecorded = true
                    incrementCounter(\.graphIndexRootOvertakes)
                    emit(.graphIndexRootOvertake, rootEpoch: rootEpoch, graphIndexPhase: .waitingForAdmission)
                }
                if explicitForeground, !graphIndexAdmissionQueue[index].explicitOvertakeRecorded {
                    graphIndexAdmissionQueue[index].explicitOvertakeRecorded = true
                    incrementCounter(\.graphIndexExplicitOvertakes)
                    emit(.graphIndexExplicitOvertake, rootEpoch: rootEpoch, graphIndexPhase: .waitingForAdmission)
                }
            }
        }

        while activeGraphIndexJobIDs.count < policy.maximumActiveGraphIndexBatchCount,
              !graphIndexAdmissionQueue.isEmpty
        {
            let eligible = graphIndexAdmissionQueue.indices.filter { index in
                let waiter = graphIndexAdmissionQueue[index]
                #if DEBUG
                    if debugGraphIndexAdmissionHolds.values.contains(where: {
                        $0.rootEpoch == waiter.rootEpoch
                    }) {
                        return false
                    }
                #endif
                guard let job = graphIndexJobs[waiter.rootEpoch],
                      job.id == waiter.jobID,
                      graphIndexJobIsCurrent(job),
                      !job.isActiveBatch,
                      activeGraphIndexBatchCount(rootEpoch: waiter.rootEpoch) <
                      policy.maximumActiveGraphIndexBatchCountPerRoot
                else { return false }
                return activeGraphIndexJobIDs.count < policy.maximumActiveGraphIndexBatchCount
            }
            guard !eligible.isEmpty else { return }
            let selectedIndex: Int = if let prioritizedGraphIndexRootEpoch,
                                        let prioritizedIndex = eligible.first(where: {
                                            graphIndexAdmissionQueue[$0].rootEpoch == prioritizedGraphIndexRootEpoch
                                        })
            {
                prioritizedIndex
            } else {
                eligible.min { lhs, rhs in
                    let left = graphIndexAdmissionQueue[lhs]
                    let right = graphIndexAdmissionQueue[rhs]
                    let leftAdmission = graphIndexRootLastAdmission[left.rootEpoch] ?? 0
                    let rightAdmission = graphIndexRootLastAdmission[right.rootEpoch] ?? 0
                    if leftAdmission != rightAdmission { return leftAdmission < rightAdmission }
                    if left.enqueueOrdinal != right.enqueueOrdinal {
                        return left.enqueueOrdinal < right.enqueueOrdinal
                    }
                    return rootEpochPrecedes(left.rootEpoch, right.rootEpoch)
                }!
            }
            let waiter = graphIndexAdmissionQueue.remove(at: selectedIndex)
            guard var job = graphIndexJobs[waiter.rootEpoch],
                  job.id == waiter.jobID,
                  graphIndexJobIsCurrent(job)
            else {
                #if DEBUG
                    debugGraphIndexAdmissionEnqueuedAtNanoseconds.removeValue(forKey: waiter.jobID)
                #endif
                waiter.continuation.resume(returning: false)
                continue
            }
            #if DEBUG
                if let enqueued = debugGraphIndexAdmissionEnqueuedAtNanoseconds.removeValue(
                    forKey: waiter.jobID
                ) {
                    let elapsed = DispatchTime.now().uptimeNanoseconds &- enqueued
                    var samples = debugGraphIndexQueueWaitMillisecondsByRootEpoch[
                        waiter.rootEpoch,
                        default: []
                    ]
                    samples.append(elapsed / 1_000_000)
                    if samples.count > 1024 {
                        samples.removeFirst(
                            samples.count - 1024
                        )
                    }
                    debugGraphIndexQueueWaitMillisecondsByRootEpoch[waiter.rootEpoch] = samples
                    debugGraphIndexQueueWaitSampleOrdinalByRootEpoch[waiter.rootEpoch, default: 0] &+= 1
                }
            #endif
            let admittedUptimeNanoseconds = uptimeNanoseconds()
            job.isQueuedForAdmission = false
            job.isActiveBatch = true
            job.phase = .readingCatalogPage
            job.admittedUptimeNanoseconds = admittedUptimeNanoseconds
            job.phaseEnteredUptimeNanoseconds = admittedUptimeNanoseconds
            job.lastProgressUptimeNanoseconds = admittedUptimeNanoseconds
            job.retry = nil
            job.isPriorityPromoted = false
            if prioritizedGraphIndexRootEpoch == waiter.rootEpoch {
                prioritizedGraphIndexRootEpoch = nil
            }
            graphIndexJobs[waiter.rootEpoch] = job
            activeGraphIndexJobIDs.insert(waiter.jobID)
            ensureAdmissionOrdinalCapacity()
            graphIndexRootLastAdmission[waiter.rootEpoch] = nextAdmissionOrdinal
            nextAdmissionOrdinal = addingChecked(nextAdmissionOrdinal, 1) ?? .max
            consecutiveDemandAdmissions = 0
            incrementCounter(\.graphIndexBatchesStarted)
            emit(.graphIndexBatchStarted, rootEpoch: waiter.rootEpoch, graphIndexPhase: .readingCatalogPage)
            waiter.continuation.resume(returning: true)
        }
    }

    func activeGraphIndexBatchCount(rootEpoch: WorkspaceCodemapRootEpoch) -> Int {
        activeGraphIndexJobIDs.count { jobID in
            if drainingGraphIndexRootEpochs[jobID] == rootEpoch {
                return true
            }
            return graphIndexJobs[rootEpoch]?.id == jobID
        }
    }

    func releaseGraphIndexAdmission(jobID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return }
        activeGraphIndexJobIDs.remove(jobID)
        job.isActiveBatch = false
        graphIndexJobs[rootEpoch] = job
        incrementCounter(\.graphIndexBatchesCompleted)
        emit(.graphIndexBatchCompleted, rootEpoch: rootEpoch)
        scheduleQueuedRequests()
        scheduleGraphIndexAdmissions()
    }

    func cancelGraphIndexAdmission(jobID: UUID) {
        let detached = graphIndexAdmissionQueue.filter { $0.jobID == jobID }
        graphIndexAdmissionQueue.removeAll { $0.jobID == jobID }
        #if DEBUG
            debugGraphIndexAdmissionEnqueuedAtNanoseconds.removeValue(forKey: jobID)
        #endif
        for waiter in detached {
            waiter.continuation.resume(returning: false)
        }
    }

    func renumberGraphIndexAdmissionQueue() {
        var ordinal: UInt64 = 1
        for index in graphIndexAdmissionQueue.indices {
            graphIndexAdmissionQueue[index].enqueueOrdinal = ordinal
            ordinal = addingChecked(ordinal, 1) ?? .max
        }
        nextGraphIndexQueueOrdinal = ordinal
    }

    func processGraphIndexBatch(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> GraphIndexBatchResult {
        defer { clearGraphIndexBatchResources(jobID: jobID, rootEpoch: rootEpoch) }
        guard let initial = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) else {
            return .cancelled
        }
        let request = WorkspaceCodemapGraphIndexCatalogPageRequest(
            rootEpoch: rootEpoch,
            token: initial.generation?.catalogToken,
            cursor: initial.cursor,
            maximumEntryCount: min(
                policy.maximumGraphIndexCatalogPageEntryCount,
                policy.maximumGraphIndexBatchCandidateCount
            ),
            maximumPathByteCount: policy.maximumGraphIndexCatalogPagePathByteCount
        )
        let pageDisposition = await catalogClient.readGraphIndexCatalogPage(request)
        guard !Task.isCancelled,
              let afterPageRead = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
        else { return .cancelled }
        let page: WorkspaceCodemapGraphIndexCatalogPage
        switch pageDisposition {
        case let .page(value):
            page = value
        case .stale:
            supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
            return .superseded
        case let .unavailable(reason):
            if reason == .rootNotCurrent {
                supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
                return .superseded
            }
            return .retry(.init(.init(reason)))
        }
        guard page.token.rootEpoch == rootEpoch,
              page.token.catalogGeneration == afterPageRead.catalogGeneration,
              page.token.ingressGeneration == afterPageRead.ingressGeneration,
              request.token == nil || request.token == page.token
        else {
            supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
            return .superseded
        }
        // One bounded root-proof check per page, not per candidate.
        guard await rootAuthorityIsCurrent(rootEpoch: rootEpoch),
              currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil
        else { return .superseded }
        switch reserveGraphIndexResources(
            jobID: jobID,
            rootEpoch: rootEpoch,
            retainedPathBytes: page.pathByteCount
        ) {
        case .reserved:
            break
        case let .retry(cause):
            return .retry(.init(cause))
        case let .budget(budget):
            finishGraphIndexForBudget(jobID: jobID, rootEpoch: rootEpoch, budget: budget)
            return .budgetLimited
        }

        if afterPageRead.generation == nil {
            guard let overlaySnapshot = await overlay.snapshot(rootEpoch: rootEpoch),
                  var job = graphIndexJobs[rootEpoch],
                  job.id == jobID,
                  graphIndexJobIsCurrent(job),
                  overlaySnapshot.catalogGeneration == job.catalogGeneration,
                  overlaySnapshot.rootAuthority == job.rootAuthority
            else { return .retry(.init(.rootStateChanged)) }
            // Re-entering the same page/generation is not durable progress.
            if let previous = job.retryCatalogToken, previous != page.token {
                job.retryAttempt = 0
                job.retryCheckpointCandidateCount = 0
            }
            job.retryCatalogToken = page.token
            job.generation = WorkspaceCodemapGraphIndexGeneration(
                catalogToken: page.token,
                rootAuthority: job.rootAuthority,
                contributionGeneration: overlaySnapshot.contributionGeneration
            )
            graphIndexJobs[rootEpoch] = job
        }
        guard let generation = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)?.generation,
              generation.catalogToken == page.token
        else { return .superseded }
        if var acceptedPageJob = graphIndexJobs[rootEpoch], acceptedPageJob.id == jobID {
            let acceptedUptimeNanoseconds = uptimeNanoseconds()
            acceptedPageJob.lastProjectedSupportedCandidateTotal = page.projectedSupportedCandidateTotal
            acceptedPageJob.pageStartProcessedCandidateBaseline =
                acceptedPageJob.progress.counts.processedCandidateCount
            acceptedPageJob.lastProgressUptimeNanoseconds = acceptedUptimeNanoseconds
            graphIndexJobs[rootEpoch] = acceptedPageJob
        }
        #if DEBUG
            recordGraphIndexDebugEvent(
                kind: .graphIndexPageAccepted,
                rootEpoch: rootEpoch,
                jobID: jobID,
                phase: .readingCatalogPage,
                numericValue: UInt64(page.entries.count),
                reason: .pageAccepted
            )
        #endif
        incrementCounter(\.graphIndexCatalogPages)
        addToCounter(\.graphIndexCatalogCandidates, UInt64(page.entries.count))
        addToCounter(\.graphIndexCatalogPathBytes, page.pathByteCount)
        emit(.graphIndexCatalogPage, rootEpoch: rootEpoch, numericValue: 1, graphIndexPhase: .readingCatalogPage)
        emit(
            .graphIndexCatalogCandidates,
            rootEpoch: rootEpoch,
            numericValue: UInt64(page.entries.count),
            graphIndexPhase: .readingCatalogPage
        )
        emit(
            .graphIndexCatalogPathBytes,
            rootEpoch: rootEpoch,
            numericValue: page.pathByteCount,
            graphIndexPhase: .readingCatalogPage
        )
        guard updateGraphIndexPhase(jobID: jobID, rootEpoch: rootEpoch, phase: .loadingEnvelopes) else {
            return .cancelled
        }
        var pipelineByFileID: [UUID: CodeMapPipelineIdentity] = [:]
        var candidatesByPipeline: [CodeMapPipelineIdentity: [WorkspaceCodemapGraphIndexCatalogCandidate]] = [:]
        do {
            for candidate in page.entries {
                let pipelineIdentity = try ensurePipeline(
                    rootEpoch: rootEpoch,
                    language: candidate.language
                )
                pipelineByFileID[candidate.identity.fileID] = pipelineIdentity
                candidatesByPipeline[pipelineIdentity, default: []].append(candidate)
            }
        } catch {
            return .retry(.init(.languageUnavailable))
        }
        guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil else {
            return .cancelled
        }
        let pendingSlots = page.entries.compactMap { candidate -> WorkspaceCodemapGraphSlot? in
            guard let pipelineIdentity = pipelineByFileID[candidate.identity.fileID] else { return nil }
            return try? WorkspaceCodemapGraphSlot.validated(
                rootEpoch: rootEpoch,
                identity: candidate.identity,
                requestGeneration: candidate.requestGeneration,
                pathGeneration: candidate.pathGeneration,
                pipelineIdentity: pipelineIdentity,
                state: .pending,
                diagnostics: WorkspaceCodemapGraphSlotDiagnostics(
                    contributionDigest: nil,
                    source: .graphIndex
                )
            ).get()
        }
        // The projection shard fixes the authoritative denominator before page one. Later
        // publications for the same token may advance slots, but cannot change that total.
        guard pendingSlots.count == page.entries.count,
              await publishGraphIndexSlots(
                  rootEpoch: rootEpoch,
                  catalogToken: page.token,
                  slots: pendingSlots,
                  projectedSupportedCandidateTotal: page.projectedSupportedCandidateTotal,
                  catalogSealed: true,
                  enumerationFinished: page.isEnd && page.entries.isEmpty
              )
        else { return .superseded }

        var manifestRecordsByPipeline: [CodeMapPipelineIdentity: [String: CodeMapRootManifestRecord]] = [:]
        for pipelineIdentity in candidatesByPipeline.keys {
            guard let records = await loadGraphIndexManifestRecords(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity
            ) else { return .cancelled }
            manifestRecordsByPipeline[pipelineIdentity] = records
        }

        var resolvedByFileID: [UUID: GraphIndexCandidateResolution] = [:]
        var misses: [WorkspaceCodemapGraphIndexCatalogCandidate] = []
        for candidate in page.entries {
            guard let pipelineIdentity = pipelineByFileID[candidate.identity.fileID],
                  case let .eligible(session)? = roots[rootEpoch],
                  session.id == afterPageRead.sessionID
            else { return .superseded }
            // Only Git roots have manifest coordinates to look a cached record up by.
            guard let gitCapability = session.capability.gitCapability else {
                misses.append(candidate)
                continue
            }
            guard let repositoryRelativePath = repositoryPath(
                loadedRootRelativePath: candidate.identity.standardizedRelativePath,
                prefix: gitCapability.repositoryRelativeLoadedRootPrefix
            ) else { return .superseded }
            let record = manifestRecordsByPipeline[pipelineIdentity]?[repositoryRelativePath]
            if let record,
               let entry = graphIndexEntry(
                   candidate: candidate,
                   pipelineIdentity: pipelineIdentity,
                   repositoryRelativePath: repositoryRelativePath,
                   record: record
               )
            {
                retainGraphIndexAutomaticSelectionRecord(
                    rootEpoch: rootEpoch,
                    pipelineIdentity: pipelineIdentity,
                    record: record
                )
                resolvedByFileID[candidate.identity.fileID] = .entry(entry, manifestRecord: nil)
            } else {
                misses.append(candidate)
            }
        }

        if !misses.isEmpty {
            guard updateGraphIndexPhase(jobID: jobID, rootEpoch: rootEpoch, phase: .classifyingBatch),
                  case let .eligible(session)? = roots[rootEpoch]
            else { return .cancelled }
            let classifications = await classifyCandidates(
                session: session,
                relativePaths: misses.map(\.identity.standardizedRelativePath)
            )
            guard !Task.isCancelled,
                  currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil
            else { return .cancelled }
            guard classifications.failure == nil,
                  classifications.classifications.count == misses.count
            else { return .retry(.init(.gitClassificationFailed)) }
            let classificationsByPath = Dictionary(
                uniqueKeysWithValues: classifications.classifications.map { ($0.relativePath, $0) }
            )
            let sourceAuthorities = await graphIndexSourceAuthorities(
                for: misses,
                classificationsByPath: classificationsByPath,
                session: session,
                job: afterPageRead
            )
            guard !Task.isCancelled,
                  let sourceAuthorityByFileID = sourceAuthorities,
                  currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil
            else { return .cancelled }
            guard updateGraphIndexPhase(jobID: jobID, rootEpoch: rootEpoch, phase: .resolvingArtifacts) else {
                return .cancelled
            }
            let maximumConcurrentResolutions = min(
                misses.count,
                policy.maximumConcurrentMaterializationCountPerOwner
            )
            beginGraphIndexBatchProgress(
                jobID: jobID,
                rootEpoch: rootEpoch,
                candidateCount: UInt64(misses.count)
            )
            let indexedResolutions = await withTaskGroup(
                of: IndexedGraphIndexCandidateResolution.self,
                returning: [IndexedGraphIndexCandidateResolution].self
            ) { group in
                var nextIndex = 0
                var completed: [IndexedGraphIndexCandidateResolution] = []
                completed.reserveCapacity(misses.count)

                while nextIndex < maximumConcurrentResolutions {
                    let index = nextIndex
                    let candidate = misses[index]
                    nextIndex += 1
                    group.addTask {
                        guard let pipelineIdentity = pipelineByFileID[candidate.identity.fileID],
                              let classification = classificationsByPath[
                                  candidate.identity.standardizedRelativePath
                              ]
                        else {
                            return IndexedGraphIndexCandidateResolution(
                                index: index,
                                fileID: candidate.identity.fileID,
                                resolution: .transient(.gitClassificationFailed)
                            )
                        }
                        let resolution = await self.resolveGraphIndexCandidate(
                            jobID: jobID,
                            rootEpoch: rootEpoch,
                            candidate: candidate,
                            pipelineIdentity: pipelineIdentity,
                            classification: classification,
                            sourceAuthority: sourceAuthorityByFileID[candidate.identity.fileID]
                        )
                        return IndexedGraphIndexCandidateResolution(
                            index: index,
                            fileID: candidate.identity.fileID,
                            resolution: resolution
                        )
                    }
                }

                while let result = await group.next() {
                    completed.append(result)
                    advanceGraphIndexBatchProgress(jobID: jobID, rootEpoch: rootEpoch)
                    guard nextIndex < misses.count else { continue }
                    let index = nextIndex
                    let candidate = misses[index]
                    nextIndex += 1
                    group.addTask {
                        guard let pipelineIdentity = pipelineByFileID[candidate.identity.fileID],
                              let classification = classificationsByPath[
                                  candidate.identity.standardizedRelativePath
                              ]
                        else {
                            return IndexedGraphIndexCandidateResolution(
                                index: index,
                                fileID: candidate.identity.fileID,
                                resolution: .transient(.gitClassificationFailed)
                            )
                        }
                        let resolution = await self.resolveGraphIndexCandidate(
                            jobID: jobID,
                            rootEpoch: rootEpoch,
                            candidate: candidate,
                            pipelineIdentity: pipelineIdentity,
                            classification: classification,
                            sourceAuthority: sourceAuthorityByFileID[candidate.identity.fileID]
                        )
                        return IndexedGraphIndexCandidateResolution(
                            index: index,
                            fileID: candidate.identity.fileID,
                            resolution: resolution
                        )
                    }
                }
                return completed.sorted { $0.index < $1.index }
            }
            guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil else {
                return .cancelled
            }
            var pageFailure: WorkspaceCodemapGraphIndexFailure?
            for result in indexedResolutions {
                let candidate = misses[result.index]
                let path = candidate.identity.standardizedRelativePath
                switch result.resolution {
                case let .entry(entry, manifestRecord):
                    clearGraphIndexFileFault(fileID: result.fileID, rootEpoch: rootEpoch)
                    resolvedByFileID[result.fileID] = .entry(
                        entry,
                        manifestRecord: manifestRecord
                    )
                case let .transient(cause):
                    // Never counted against the file: the host, Git or the root is at fault.
                    pageFailure = pageFailure ?? .init(cause, path: path)
                case let .fileFault(fault):
                    guard let pipelineIdentity = pipelineByFileID[result.fileID],
                          recordGraphIndexFileFault(
                              fault,
                              candidate: candidate,
                              jobID: jobID,
                              rootEpoch: rootEpoch
                          )
                    else {
                        pageFailure = pageFailure ?? .init(.sourceUnavailable, path: path)
                        continue
                    }
                    resolvedByFileID[result.fileID] = .entry(
                        WorkspaceCodemapGraphIndexEntry(
                            identity: candidate.identity,
                            requestGeneration: candidate.requestGeneration,
                            pathGeneration: candidate.pathGeneration,
                            pipelineIdentity: pipelineIdentity,
                            outcome: .terminalExcluded(.fileFault(fault))
                        ),
                        manifestRecord: nil
                    )
                case let .budget(budget):
                    finishGraphIndexForBudget(jobID: jobID, rootEpoch: rootEpoch, budget: budget)
                    return .budgetLimited
                }
            }
            if let pageFailure { return .retry(pageFailure) }
        }

        let orderedResolutions = page.entries.compactMap { candidate in
            resolvedByFileID[candidate.identity.fileID]
        }
        guard orderedResolutions.count == page.entries.count else {
            return .retry(.init(.accountingMismatch))
        }
        let entries = orderedResolutions.compactMap { resolution -> WorkspaceCodemapGraphIndexEntry? in
            guard case let .entry(entry, _) = resolution else { return nil }
            return entry
        }
        guard entries.count == page.entries.count else { return .retry(.init(.accountingMismatch)) }

        if page.isEnd {
            let tokenDisposition = await catalogClient.revalidateGraphIndexCatalogToken(
                rootEpoch,
                page.token
            )
            guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil else {
                return .cancelled
            }
            switch tokenDisposition {
            case .current:
                break
            case .stale:
                supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
                return .superseded
            case let .unavailable(reason):
                return .retry(.init(.init(reason)))
            }
        }

        let pageLastCursor = page.entries.last.map {
            WorkspaceCodemapGraphIndexCatalogCursor(
                standardizedRelativePath: $0.identity.standardizedRelativePath,
                fileID: $0.identity.fileID
            )
        } ?? currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)?.lastProcessedCursor
        let catalogCompletion: WorkspaceCodemapGraphIndexCatalogCompletion? = page.isEnd
            ? WorkspaceCodemapGraphIndexCatalogCompletion(
                token: page.token,
                finalCursor: pageLastCursor,
                supportedCandidateCount: page.supportedCandidateCountThroughPage
            )
            : nil

        let manifestRecords = orderedResolutions.compactMap { resolution -> CodeMapRootManifestRecord? in
            guard case let .entry(_, record) = resolution else { return nil }
            return record
        }
        let changeGroups: [GraphIndexChangeGroup]
        switch graphIndexChangeGroups(entries) {
        case let .groups(groups):
            changeGroups = groups
        case let .budget(budget):
            finishGraphIndexForBudget(
                jobID: jobID,
                rootEpoch: rootEpoch,
                budget: budget
            )
            return .budgetLimited
        }
        let retainedGraphIndexBytes = changeGroups.reduce(0) {
            addingSaturating($0, $1.byteCount)
        }
        switch reserveGraphIndexResources(
            jobID: jobID,
            rootEpoch: rootEpoch,
            retainedGraphIndexBytes: retainedGraphIndexBytes
        ) {
        case .reserved:
            break
        case let .retry(cause):
            return .retry(.init(cause))
        case let .budget(budget):
            finishGraphIndexForBudget(jobID: jobID, rootEpoch: rootEpoch, budget: budget)
            return .budgetLimited
        }

        var progress = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)?.progress ?? .notStarted
        if changeGroups.isEmpty {
            let delta = WorkspaceCodemapGraphIndexProgressDelta(
                counts: .zero,
                catalogPageCount: 1,
                catalogPathByteCount: page.pathByteCount,
                publishedGraphChangeCount: 0,
                publishedGraphChangeByteCount: 0
            )
            let advance = progress.advancing(
                to: .checkpointed,
                by: delta,
                catalogCompletion: catalogCompletion
            )
            guard case let .success(advanced) = advance else {
                let budget = switch advance {
                case let .failure(error): graphIndexOverflowBudget(error)
                case .success: preconditionFailure("Expected graphIndex accounting failure.")
                }
                finishGraphIndexForBudget(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    budget: budget
                )
                return .budgetLimited
            }
            progress = advanced
            updateGraphIndexProgress(jobID: jobID, rootEpoch: rootEpoch, progress: progress)
        } else {
            var publishedChangeThisPage = false
            for (index, group) in changeGroups.enumerated() {
                guard var job = graphIndexJobs[rootEpoch], job.id == jobID,
                      job.nextGraphChangeSequence < UInt64.max
                else {
                    finishGraphIndexForBudget(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        budget: WorkspaceCodemapGraphIndexBudget(
                            dimension: .catalogEntries,
                            attempted: .max,
                            limit: .max - 1
                        )
                    )
                    return .budgetLimited
                }
                let counts = graphIndexCounts(group.entries)
                let isLast = index == changeGroups.count - 1
                let delta = WorkspaceCodemapGraphIndexProgressDelta(
                    counts: counts,
                    catalogPageCount: isLast ? 1 : 0,
                    catalogPathByteCount: isLast ? page.pathByteCount : 0,
                    publishedGraphChangeCount: 1,
                    publishedGraphChangeByteCount: group.byteCount
                )
                guard case let .success(advanced) = progress.advancing(
                    to: .publishingGraphChanges,
                    by: delta,
                    catalogCompletion: isLast ? catalogCompletion : nil
                ) else {
                    return pageRetry(.accountingMismatch, publishedChangeThisPage)
                }
                switch reserveGraphIndexResources(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    stagedGraphBytes: group.byteCount
                ) {
                case .reserved:
                    break
                case let .retry(cause):
                    return pageRetry(cause, publishedChangeThisPage)
                case let .budget(budget):
                    finishGraphIndexForBudget(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        budget: budget
                    )
                    return .budgetLimited
                }
                let disposition = await publishGraphIndexEntries(
                    group.entries,
                    progress: advanced,
                    enumerationFinished: false,
                    jobID: jobID,
                    rootEpoch: rootEpoch
                )
                releaseStagedGraphIndexBytes(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    byteCount: group.byteCount
                )
                guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil else {
                    return .cancelled
                }
                switch disposition {
                case let .accepted(accepted), let .exactDuplicate(accepted):
                    progress = accepted
                    publishedChangeThisPage = true
                    job = graphIndexJobs[rootEpoch]!
                    job.progress = accepted
                    job.nextGraphChangeSequence += 1
                    job.lastProgressUptimeNanoseconds = uptimeNanoseconds()
                    job.retry = nil
                    graphIndexJobs[rootEpoch] = job
                    incrementCounter(\.graphIndexChangesPublished)
                    addToCounter(\.graphIndexChangeBytes, group.byteCount)
                    if job.nextGraphChangeSequence == 1 {
                        incrementCounter(\.graphIndexFirstChanges)
                        emit(
                            .graphIndexFirstChange,
                            rootEpoch: rootEpoch,
                            numericValue: group.byteCount,
                            graphIndexPhase: .publishingGraphChanges
                        )
                    }
                    emit(
                        .graphIndexChangePublished,
                        rootEpoch: rootEpoch,
                        numericValue: group.byteCount,
                        graphIndexPhase: .publishingGraphChanges
                    )
                case .stale, .superseded:
                    switch await graphIndexPublicationStalenessResult(
                        jobID: jobID,
                        rootEpoch: rootEpoch
                    ) {
                    case .restartGeneration:
                        return .restartGeneration
                    case let .retry(cause):
                        return pageRetry(cause, publishedChangeThisPage)
                    case .terminal:
                        supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
                        return .superseded
                    }
                case let .budget(dimension, attempted, limit):
                    finishGraphIndexForBudget(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        budget: WorkspaceCodemapGraphIndexBudget(
                            dimension: dimension,
                            attempted: attempted,
                            limit: limit
                        )
                    )
                    return .budgetLimited
                case .unavailable:
                    return pageRetry(.publicationUnavailable, publishedChangeThisPage)
                case .busy:
                    return .retry(.init(.hostBusy))
                }
            }
        }

        if !manifestRecords.isEmpty {
            guard updateGraphIndexPhase(
                jobID: jobID,
                rootEpoch: rootEpoch,
                phase: .stagingManifestCache
            ) else { return .cancelled }
            let recordsByPipeline = Dictionary(
                grouping: manifestRecords,
                by: { $0.artifactKey.pipelineIdentity }
            )
            for (pipelineIdentity, records) in recordsByPipeline {
                guard stageGraphIndexManifestRecords(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    pipelineIdentity: pipelineIdentity,
                    records: records
                ) else { return .cancelled }
            }
        }

        guard var job = graphIndexJobs[rootEpoch], job.id == jobID else { return .cancelled }
        // Change progress already includes this page. For an empty page it was advanced above.
        guard job.progress.counts.supportedCandidateCount == page.supportedCandidateCountThroughPage
        else {
            supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
            return .superseded
        }
        job.cursor = page.nextCursor
        job.lastProcessedCursor = pageLastCursor
        progress = graphIndexProgress(progress, phase: .checkpointed)
        let checkpointedUptimeNanoseconds = uptimeNanoseconds()
        job.phase = .checkpointed
        job.phaseEnteredUptimeNanoseconds = checkpointedUptimeNanoseconds
        job.lastProgressUptimeNanoseconds = checkpointedUptimeNanoseconds
        job.progress = progress
        job.inBatchProgress = nil
        job.pageStartProcessedCandidateBaseline = nil
        // Replaying a checkpoint (including the final page) is not new durable progress.
        if page.supportedCandidateCountThroughPage > job.retryCheckpointCandidateCount {
            job.retryAttempt = 0
            job.lastFailure = nil
            job.slowRetryAttempt = 0
            job.retryCheckpointCandidateCount = page.supportedCandidateCountThroughPage
        }
        let resumedAfterStop = job.isSlowRetrying
        job.isSlowRetrying = false
        job.retry = nil
        if !job.workerRecoveryExhausted {
            job.workerRecoveryCount = 0
        }
        job.checkpoint = makeGraphIndexCheckpoint(job)
        graphIndexJobs[rootEpoch] = job
        if resumedAfterStop { publishGraphIndexExecutionState(rootEpoch: rootEpoch) }
        #if DEBUG
            recordGraphIndexDebugEvent(
                kind: .graphIndexCheckpointed,
                rootEpoch: rootEpoch,
                jobID: jobID,
                phase: .checkpointed,
                reason: .checkpointed
            )
        #endif

        guard page.isEnd else { return .checkpointed }
        guard let completion = catalogCompletion,
              progress.catalogCompletion == completion
        else { return .retry(.init(.accountingMismatch)) }
        // Final publication also validates root currentness: a completed coverage must describe the
        // root that is bound now, not the one bound when enumeration began.
        guard await rootAuthorityIsCurrent(rootEpoch: rootEpoch),
              currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil
        else { return .superseded }
        let finalDisposition = await publishGraphIndexEntries(
            [],
            progress: progress,
            enumerationFinished: true,
            jobID: jobID,
            rootEpoch: rootEpoch
        )
        switch finalDisposition {
        case .accepted, .exactDuplicate:
            // The graph applies publications on its own pull loop. Completion is observable, so
            // it is only reported once the graph has applied the completing publication: a
            // caller that sees `.complete` then reads a snapshot with full coverage.
            _ = await flushSelectionGraph(rootEpoch: rootEpoch)
        case .stale, .superseded, .budget, .unavailable, .busy:
            break
        }
        guard var completedJob = graphIndexJobs[rootEpoch], completedJob.id == jobID else {
            return .cancelled
        }
        switch finalDisposition {
        case let .accepted(accepted), let .exactDuplicate(accepted):
            let completedUptimeNanoseconds = uptimeNanoseconds()
            let hasSealWork = completedJob.manifestStages.values.contains {
                !$0.isDegraded && !$0.stagedRecordsByPath.isEmpty
            }
            // A filesystem root has no manifest to seal, so its completed graph must not claim
            // durable persistence. Only Git roots reach the durable/degraded seal outcomes.
            completedJob.manifestSealState = if graphIndexJobHasManifestLifecycle(completedJob) {
                hasSealWork ? .enumerationSealed : (
                    completedJob.manifestStages.values.contains(where: \.isDegraded)
                        ? .degraded
                        : .durable
                )
            } else {
                .notApplicable
            }
            completedJob.phase = hasSealWork ? .persistingManifestCache : .complete
            completedJob.phaseEnteredUptimeNanoseconds = completedUptimeNanoseconds
            completedJob.lastProgressUptimeNanoseconds = completedUptimeNanoseconds
            completedJob.progress = accepted
            completedJob.inBatchProgress = nil
            completedJob.pageStartProcessedCandidateBaseline = nil
            completedJob.retryAttempt = 0
            completedJob.lastFailure = nil
            completedJob.retry = nil
            completedJob.checkpoint = makeGraphIndexCheckpoint(completedJob)
            graphIndexJobs[rootEpoch] = completedJob
            dropGraphIndexFileFaultsNotObserved(by: jobID, rootEpoch: rootEpoch)
            incrementCounter(\.graphIndexCoveragesCompleted)
            emit(.graphIndexCoverageComplete, rootEpoch: rootEpoch, graphIndexPhase: .complete)
            return .complete
        case .stale, .superseded:
            switch await graphIndexPublicationStalenessResult(
                jobID: jobID,
                rootEpoch: rootEpoch
            ) {
            case .restartGeneration:
                return .restartGeneration
            case let .retry(cause):
                return .restartPage(.init(cause))
            case .terminal:
                supersedeGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch)
                return .superseded
            }
        case let .budget(dimension, attempted, limit):
            finishGraphIndexForBudget(
                jobID: jobID,
                rootEpoch: rootEpoch,
                budget: WorkspaceCodemapGraphIndexBudget(
                    dimension: dimension,
                    attempted: attempted,
                    limit: limit
                )
            )
            return .budgetLimited
        case .unavailable:
            return .retry(.init(.publicationUnavailable))
        case .busy:
            return .retry(.init(.hostBusy))
        }
    }

    /// Issues source authorities for the candidates whose bytes may be read, keyed by file ID.
    /// Returns nil when the capability service could not answer for the whole batch.
    func graphIndexSourceAuthorities(
        for candidates: [WorkspaceCodemapGraphIndexCatalogCandidate],
        classificationsByPath: [String: GitBlobIdentityClassification],
        session: Session,
        job: GraphIndexJob
    ) async -> [UUID: WorkspaceCodemapSourceAuthorityToken]? {
        let authorityCandidates = candidates.compactMap { candidate
            -> (UUID, WorkspaceCodemapSourceAuthorityRequest)? in
            guard let classification = classificationsByPath[
                candidate.identity.standardizedRelativePath
            ], classificationBinding(
                classification,
                session: session,
                expectedRelativePath: candidate.identity.standardizedRelativePath
            ) != nil else { return nil }
            switch classification.outcome {
            case .oidEligible, .requiresValidatedWorktreeBytes:
                break
            case .securityExcluded, .unsupported, .unavailable:
                return nil
            }
            let currentPathGeneration = session.pathGenerations[
                candidate.identity.standardizedRelativePath
            ] ?? job.ingressGeneration
            return (
                candidate.identity.fileID,
                WorkspaceCodemapSourceAuthorityRequest(
                    candidateRootRelativePath: candidate.identity.standardizedRelativePath,
                    observedPathGeneration: candidate.pathGeneration,
                    currentPathGeneration: currentPathGeneration,
                    observedIngressGeneration: job.ingressGeneration,
                    currentIngressGeneration: session.registration.ingressGeneration
                )
            )
        }
        let issuedAuthorities = await capabilityService.makeSourceAuthorities(
            capability: session.capability,
            observedRootEpoch: job.rootEpoch,
            observedRootAuthority: job.rootAuthority,
            candidates: authorityCandidates.map(\.1)
        )
        guard issuedAuthorities.count == authorityCandidates.count else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(
            authorityCandidates.map(\.0),
            issuedAuthorities
        ).compactMap { pair in
            pair.1.map { (pair.0, $0) }
        })
    }

    /// Retrying a page that already published part of itself has to replay the whole page.
    private func pageRetry(
        _ cause: WorkspaceCodemapGraphIndexFailureCause,
        _ publishedChangeThisPage: Bool
    ) -> GraphIndexBatchResult {
        publishedChangeThisPage ? .restartPage(.init(cause)) : .retry(.init(cause))
    }

    func persistGraphIndexManifestSeal(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        guard var job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              let generation = job.generation
        else { return }
        let pipelineIdentities = Array(job.manifestStages.keys)
        job.manifestSealState = .persisting
        job.phase = .persistingManifestCache
        job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
        graphIndexJobs[rootEpoch] = job

        for pipelineIdentity in pipelineIdentities {
            guard let current = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
                  let stage = current.manifestStages[pipelineIdentity]
            else { return }
            guard !stage.isDegraded, !stage.stagedRecordsByPath.isEmpty else {
                heartbeatGraphIndexManifestSealStage(jobID: jobID, rootEpoch: rootEpoch)
                continue
            }
            let submission = await submitManifestMutations(
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                mutations: stage.stagedRecordsByPath.values.map(ManifestMutation.upsert),
                proof: .graphIndex(
                    jobID: jobID,
                    generation: generation,
                    origin: .enumerationSeal
                ),
                retainRecordsInMemory: true
            )
            guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil else { return }
            switch submission {
            case .persisted:
                finishGraphIndexManifestStage(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    pipelineIdentity: pipelineIdentity,
                    degraded: false
                )
            case let .staleAuthority(observedAuthority):
                if let restampedRecords = recoverVirginGraphIndexSealAuthority(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    pipelineIdentity: pipelineIdentity,
                    observedAuthority: observedAuthority
                ) {
                    let recovery = await submitManifestMutations(
                        rootEpoch: rootEpoch,
                        pipelineIdentity: pipelineIdentity,
                        mutations: restampedRecords.map(ManifestMutation.upsert),
                        proof: .graphIndex(
                            jobID: jobID,
                            generation: generation,
                            origin: .enumerationSeal
                        ),
                        retainRecordsInMemory: true
                    )
                    let recoveryPersisted = if case .persisted = recovery { true } else { false }
                    finishGraphIndexManifestStage(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        pipelineIdentity: pipelineIdentity,
                        degraded: !recoveryPersisted
                    )
                } else {
                    finishGraphIndexManifestStage(
                        jobID: jobID,
                        rootEpoch: rootEpoch,
                        pipelineIdentity: pipelineIdentity,
                        degraded: true
                    )
                }
            case .discarded, .durabilityFailure, .retry, .budget:
                finishGraphIndexManifestStage(
                    jobID: jobID,
                    rootEpoch: rootEpoch,
                    pipelineIdentity: pipelineIdentity,
                    degraded: true
                )
            }
            heartbeatGraphIndexManifestSealStage(jobID: jobID, rootEpoch: rootEpoch)
        }
        guard var completed = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) else { return }
        completed.manifestSealState = if graphIndexJobHasManifestLifecycle(completed) {
            completed.manifestStages.values.contains(where: \.isDegraded) ? .degraded : .durable
        } else {
            .notApplicable
        }
        completed.phase = .complete
        let completedUptimeNanoseconds = uptimeNanoseconds()
        completed.phaseEnteredUptimeNanoseconds = completedUptimeNanoseconds
        completed.lastProgressUptimeNanoseconds = completedUptimeNanoseconds
        completed.checkpoint = makeGraphIndexCheckpoint(completed)
        releaseGraphIndexManifestStageStorage(&completed)
        graphIndexJobs[rootEpoch] = completed
    }

    func heartbeatGraphIndexManifestSealStage(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard var job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) else { return }
        job.lastProgressUptimeNanoseconds = uptimeNanoseconds()
        graphIndexJobs[rootEpoch] = job
    }

    func recoverVirginGraphIndexSealAuthority(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        observedAuthority: CodeMapRootManifestAuthority
    ) -> [CodeMapRootManifestRecord]? {
        guard var job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              var stage = job.manifestStages[pipelineIdentity],
              stage.wasVirginAtLoad,
              !stage.sealAuthorityRecoveryAttempted
        else { return nil }
        stage.sealAuthorityRecoveryAttempted = true
        job.manifestStages[pipelineIdentity] = stage
        graphIndexJobs[rootEpoch] = job

        guard case var .eligible(session)? = roots[rootEpoch],
              var pipeline = session.pipelines[pipelineIdentity],
              var gitPipeline = pipeline.git,
              pipeline.id == stage.pipelineSessionID,
              gitPipeline.namespace == stage.namespace,
              observedAuthority != gitPipeline.authority,
              observedAuthority.authorityGeneration >= gitPipeline.authority.authorityGeneration,
              observedAuthority.authorityGeneration < UInt64.max,
              gitPipeline.persistedManifestRevision == 0,
              gitPipeline.manifestRevision == 1,
              gitPipeline.pendingManifestChanges.isEmpty
        else { return nil }
        let stagedPaths = Set(stage.stagedRecordsByPath.keys)
        guard Set(gitPipeline.manifestRecords.keys).isSubset(of: stagedPaths),
              Set(gitPipeline.automaticSelectionCandidateRecords.keys).isSubset(of: stagedPaths)
        else { return nil }
        let workKey = ManifestWriterWorkKey(
            scope: PipelineScope(rootEpoch: rootEpoch, pipelineIdentity: pipelineIdentity),
            sessionID: session.id,
            pipelineSessionID: pipeline.id
        )
        if let writer = manifestWriters[gitPipeline.namespace] {
            guard writer.inFlightBatch?.workKey != workKey,
                  writer.deferredHeadBatch?.workKey != workKey,
                  !writer.queuedWork.contains(where: { $0.workKey == workKey }),
                  !writer.deferredWork.contains(where: { $0.workKey == workKey })
            else { return nil }
        }
        let currentAuthority = gitPipeline.authority
        guard let liftedAuthority = try? CodeMapRootManifestAuthority(
            authorityGeneration: observedAuthority.authorityGeneration + 1,
            repositoryBindingEpoch: currentAuthority.repositoryBindingEpoch,
            worktreeBindingEpoch: currentAuthority.worktreeBindingEpoch,
            layoutGeneration: currentAuthority.layoutGeneration,
            indexGeneration: currentAuthority.indexGeneration,
            checkoutConfigurationGeneration: currentAuthority.checkoutConfigurationGeneration,
            attributeGeneration: currentAuthority.attributeGeneration,
            sparseGeneration: currentAuthority.sparseGeneration,
            metadataGeneration: currentAuthority.metadataGeneration
        ) else { return nil }
        let restamped = stage.stagedRecordsByPath.values.compactMap {
            try? $0.restampedVerifiedAuthority(
                namespace: gitPipeline.namespace,
                authority: liftedAuthority
            )
        }
        guard restamped.count == stage.stagedRecordsByPath.count else { return nil }
        gitPipeline.authority = liftedAuthority
        gitPipeline.previouslyObservedManifestAuthority = observedAuthority
        for record in restamped {
            gitPipeline.manifestRecords[record.repositoryRelativePath] = record
            if record.contributionEnvelope != nil {
                gitPipeline.automaticSelectionCandidateRecords[record.repositoryRelativePath] = record
            }
            stage.cachedRecordsByPath[record.repositoryRelativePath] = record
            stage.stagedRecordsByPath[record.repositoryRelativePath] = record
        }
        pipeline.git = gitPipeline
        session.pipelines[pipelineIdentity] = pipeline
        roots[rootEpoch] = .eligible(session)
        job.manifestStages[pipelineIdentity] = stage
        graphIndexJobs[rootEpoch] = job
        return restamped
    }

    func finishGraphIndexManifestStage(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        degraded: Bool
    ) {
        guard var job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              var stage = job.manifestStages[pipelineIdentity]
        else { return }
        let releasedByteCount = stage.stagedByteCount
        graphIndexManifestStagedByteCount = graphIndexManifestStagedByteCount >= releasedByteCount
            ? graphIndexManifestStagedByteCount - releasedByteCount
            : 0
        job.manifestStagedByteCount = job.manifestStagedByteCount >= releasedByteCount
            ? job.manifestStagedByteCount - releasedByteCount
            : 0
        stage.stagedRecordsByPath.removeAll(keepingCapacity: false)
        stage.stagedByteCount = 0
        stage.isDegraded = stage.isDegraded || degraded
        job.manifestStages[pipelineIdentity] = stage
        graphIndexJobs[rootEpoch] = job
    }

    func loadGraphIndexManifestRecords(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity
    ) async -> [String: CodeMapRootManifestRecord]? {
        guard let job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              case let .eligible(session)? = roots[rootEpoch],
              let pipeline = session.pipelines[pipelineIdentity]
        else { return nil }
        // A filesystem root has no manifest to load; every candidate resolves from current bytes.
        guard let gitPipeline = pipeline.git else { return [:] }
        if let stage = job.manifestStages[pipelineIdentity] {
            guard stage.namespace == gitPipeline.namespace,
                  stage.pipelineSessionID == pipeline.id
            else { return nil }
            return stage.cachedRecordsByPath
        }
        incrementCounter(\.manifestLoads)
        #if DEBUG
            incrementCounter(\.graphIndexPageManifestLoads)
            let debugLoadStartedUptimeNanoseconds = uptimeNanoseconds()
            updateDebugManifestMeasurements(
                rootEpoch: rootEpoch,
                jobID: jobID,
                origin: .page
            ) { $0.add(\.loadCount) }
        #endif
        let load: CodeMapRootManifestLoadResult
        do {
            load = try await runtime.manifestStore.loadCurrentManifest(
                namespace: gitPipeline.namespace,
                currentAuthority: gitPipeline.authority
            )
        } catch {
            #if DEBUG
                let debugLoadCompletedUptimeNanoseconds = uptimeNanoseconds()
                updateDebugManifestMeasurements(
                    rootEpoch: rootEpoch,
                    jobID: jobID,
                    origin: .page
                ) {
                    $0.add(
                        \.loadDurationNanoseconds,
                        elapsedNanoseconds(
                            from: debugLoadStartedUptimeNanoseconds,
                            to: debugLoadCompletedUptimeNanoseconds
                        )
                    )
                }
            #endif
            guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil else { return nil }
            incrementCounter(\.graphIndexEnvelopeInvalid)
            emit(.graphIndexEnvelopeInvalid, rootEpoch: rootEpoch, graphIndexPhase: .loadingEnvelopes)
            return installGraphIndexManifestStage(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                records: [],
                observedAuthority: nil,
                isDegraded: true
            )
        }
        #if DEBUG
            let debugLoadCompletedUptimeNanoseconds = uptimeNanoseconds()
            updateDebugManifestMeasurements(
                rootEpoch: rootEpoch,
                jobID: jobID,
                origin: .page
            ) {
                $0.add(
                    \.loadDurationNanoseconds,
                    elapsedNanoseconds(
                        from: debugLoadStartedUptimeNanoseconds,
                        to: debugLoadCompletedUptimeNanoseconds
                    )
                )
            }
        #endif
        guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil,
              job.sessionID == session.id
        else { return nil }
        switch load {
        case .miss:
            emit(.manifestLoadMiss, rootEpoch: rootEpoch)
            updateGraphIndexPipelineScope(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                manifestGeneration: nil
            )
            return installGraphIndexManifestStage(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                records: [],
                observedAuthority: nil,
                isDegraded: false
            )
        case let .stale(existingAuthority):
            guard currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch) != nil,
                  case var .eligible(currentSession)? = roots[rootEpoch],
                  currentSession.id == session.id,
                  var currentPipeline = currentSession.pipelines[pipelineIdentity],
                  currentPipeline.id == pipeline.id
            else { return nil }
            _ = liftManifestAuthorityIfVirgin(
                scope: PipelineScope(rootEpoch: rootEpoch, pipelineIdentity: pipelineIdentity),
                observedAuthority: existingAuthority,
                session: &currentSession,
                pipeline: &currentPipeline
            )
            currentSession.pipelines[pipelineIdentity] = currentPipeline
            roots[rootEpoch] = .eligible(currentSession)
            incrementCounter(\.graphIndexEnvelopeStale)
            emit(.graphIndexEnvelopeStale, rootEpoch: rootEpoch, graphIndexPhase: .loadingEnvelopes)
            updateGraphIndexPipelineScope(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                manifestGeneration: nil
            )
            return installGraphIndexManifestStage(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                records: [],
                observedAuthority: existingAuthority,
                isDegraded: false
            )
        case let .hit(snapshot):
            guard snapshot.namespace == gitPipeline.namespace,
                  snapshot.authority == gitPipeline.authority
            else {
                incrementCounter(\.graphIndexEnvelopeStale)
                return [:]
            }
            emit(.manifestLoadHit, rootEpoch: rootEpoch, numericValue: UInt64(snapshot.records.count))
            updateGraphIndexPipelineScope(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                manifestGeneration: snapshot.manifestGeneration
            )
            return installGraphIndexManifestStage(
                jobID: jobID,
                rootEpoch: rootEpoch,
                pipelineIdentity: pipelineIdentity,
                records: snapshot.records,
                observedAuthority: snapshot.authority,
                isDegraded: false
            )
        }
    }

    func installGraphIndexManifestStage(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        records: [CodeMapRootManifestRecord],
        observedAuthority: CodeMapRootManifestAuthority?,
        isDegraded: Bool
    ) -> [String: CodeMapRootManifestRecord]? {
        guard var job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              case var .eligible(session)? = roots[rootEpoch],
              var pipeline = session.pipelines[pipelineIdentity],
              let gitPipeline = pipeline.git
        else { return nil }
        if let observedAuthority {
            pipeline.git?.previouslyObservedManifestAuthority = observedAuthority
        }
        let retainedCount = job.manifestStages.values.reduce(0) {
            addingSaturating($0, $1.cachedRecordsByPath.count)
        }
        let projectedCount = addingSaturating(retainedCount, records.count)
        let exceedsRecordCap = projectedCount > policy.maximumRetainedManifestRecordCountPerRoot
        let cachedRecordsByPath = exceedsRecordCap
            ? [:]
            : Dictionary(uniqueKeysWithValues: records.map { ($0.repositoryRelativePath, $0) })
        let scope = PipelineScope(rootEpoch: rootEpoch, pipelineIdentity: pipelineIdentity)
        job.manifestStages[pipelineIdentity] = GraphIndexManifestStage(
            namespace: gitPipeline.namespace,
            pipelineSessionID: pipeline.id,
            cachedRecordsByPath: cachedRecordsByPath,
            stagedRecordsByPath: [:],
            stagedByteCount: 0,
            isDegraded: isDegraded || exceedsRecordCap,
            sealAuthorityRecoveryAttempted: false,
            wasVirginAtLoad: manifestPipelineIsVirgin(
                scope: scope,
                session: session,
                pipeline: pipeline
            )
        )
        session.pipelines[pipelineIdentity] = pipeline
        roots[rootEpoch] = .eligible(session)
        graphIndexJobs[rootEpoch] = job
        return cachedRecordsByPath
    }

    func stageGraphIndexManifestRecords(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        records: [CodeMapRootManifestRecord]
    ) -> Bool {
        guard graphIndexManifestStageIsCurrent(
            jobID: jobID,
            rootEpoch: rootEpoch,
            pipelineIdentity: pipelineIdentity
        ) else { return false }
        // Runs once per page. Move the job and its stage out of their containers so the
        // root-sized cached/staged record tables are updated in place instead of copied.
        guard var job = graphIndexJobs.removeValue(forKey: rootEpoch) else { return false }
        defer { graphIndexJobs[rootEpoch] = job }
        guard var stage = job.manifestStages.removeValue(forKey: pipelineIdentity) else { return false }
        defer { job.manifestStages[pipelineIdentity] = stage }
        guard !stage.isDegraded else { return true }

        var projectedStageBytes = stage.stagedByteCount
        var projectedGlobalBytes = graphIndexManifestStagedByteCount
        var projectedCachedCount = job.manifestStages.values.reduce(stage.cachedRecordsByPath.count) {
            addingSaturating($0, $1.cachedRecordsByPath.count)
        }
        for record in records {
            let oldByteCount = stage.stagedRecordsByPath[record.repositoryRelativePath].map {
                manifestMutationByteCount(.upsert($0))
            } ?? 0
            let newByteCount = manifestMutationByteCount(.upsert(record))
            projectedStageBytes = projectedStageBytes >= oldByteCount
                ? projectedStageBytes - oldByteCount
                : 0
            projectedGlobalBytes = projectedGlobalBytes >= oldByteCount
                ? projectedGlobalBytes - oldByteCount
                : 0
            projectedStageBytes = addingSaturating(projectedStageBytes, newByteCount)
            projectedGlobalBytes = addingSaturating(projectedGlobalBytes, newByteCount)
            if stage.cachedRecordsByPath[record.repositoryRelativePath] == nil {
                projectedCachedCount = addingSaturating(projectedCachedCount, 1)
            }
            guard projectedCachedCount <= policy.maximumRetainedManifestRecordCountPerRoot,
                  projectedStageBytes <= policy.maximumQueuedGraphIndexManifestMutationByteCountPerRoot,
                  projectedGlobalBytes <= policy.maximumQueuedGraphIndexManifestMutationByteCount
            else {
                graphIndexManifestStagedByteCount = graphIndexManifestStagedByteCount >= stage.stagedByteCount
                    ? graphIndexManifestStagedByteCount - stage.stagedByteCount
                    : 0
                job.manifestStagedByteCount = job.manifestStagedByteCount >= stage.stagedByteCount
                    ? job.manifestStagedByteCount - stage.stagedByteCount
                    : 0
                stage.stagedRecordsByPath.removeAll(keepingCapacity: false)
                stage.stagedByteCount = 0
                stage.isDegraded = true
                job.manifestSealState = .degraded
                return true
            }
            stage.cachedRecordsByPath[record.repositoryRelativePath] = record
            stage.stagedRecordsByPath[record.repositoryRelativePath] = record
        }
        let priorStageByteCount = stage.stagedByteCount
        stage.stagedByteCount = projectedStageBytes
        job.manifestStagedByteCount = job.manifestStagedByteCount >= priorStageByteCount
            ? job.manifestStagedByteCount - priorStageByteCount
            : 0
        job.manifestStagedByteCount = addingSaturating(
            job.manifestStagedByteCount,
            projectedStageBytes
        )
        graphIndexManifestStagedByteCount = projectedGlobalBytes
        return true
    }

    func graphIndexManifestStageIsCurrent(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity
    ) -> Bool {
        guard let job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch),
              let stage = job.manifestStages[pipelineIdentity],
              case let .eligible(session)? = roots[rootEpoch],
              let pipeline = session.pipelines[pipelineIdentity],
              let gitPipeline = pipeline.git
        else { return false }
        return stage.namespace == gitPipeline.namespace && stage.pipelineSessionID == pipeline.id
    }
}
