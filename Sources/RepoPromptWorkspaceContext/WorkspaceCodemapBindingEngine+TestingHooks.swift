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
    #if DEBUG
        func debugAcquireGraphIndexAdmissionHold(
            rootEpoch: WorkspaceCodemapRootEpoch,
            expiresAfterMilliseconds: UInt64
        ) -> (
            holdID: UUID,
            metrics: [String: UInt64],
            queueWaitMilliseconds: [UInt64]
        )? {
            guard !isShuttingDown, !shutdownComplete, roots[rootEpoch] != nil else { return nil }
            let holdID = UUID()
            let expiryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: expiresAfterMilliseconds * 1_000_000)
                guard !Task.isCancelled else { return }
                _ = await self?.debugReleaseGraphIndexAdmissionHold(
                    holdID,
                    rootEpoch: rootEpoch
                )
            }
            debugGraphIndexAdmissionHolds[holdID] = DebugGraphIndexAdmissionHold(
                rootEpoch: rootEpoch,
                expiryTask: expiryTask
            )
            let snapshot = debugGraphIndexAdmissionSnapshot(rootEpoch: rootEpoch)
            return (holdID, snapshot.metrics, snapshot.queueWaitMilliseconds)
        }

        func debugReleaseGraphIndexAdmissionHold(
            _ holdID: UUID,
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (
            released: Bool,
            metrics: [String: UInt64],
            queueWaitMilliseconds: [UInt64]
        ) {
            let owned = debugGraphIndexAdmissionHolds[holdID]
            let released = owned?.rootEpoch == rootEpoch
            if released, let hold = debugGraphIndexAdmissionHolds.removeValue(forKey: holdID) {
                hold.expiryTask.cancel()
                scheduleGraphIndexAdmissions()
            }
            let snapshot = debugGraphIndexAdmissionSnapshot(rootEpoch: rootEpoch)
            return (released, snapshot.metrics, snapshot.queueWaitMilliseconds)
        }

        func debugGraphIndexEvents(
            rootID: UUID? = nil,
            sinceOrdinal: UInt64?,
            limit: Int
        ) -> WorkspaceCodemapGraphIndexDebugEventPage {
            debugGraphIndexEventRing.page(
                rootID: rootID,
                sinceOrdinal: sinceOrdinal,
                limit: limit
            )
        }

        func debugGraphIndexJobSnapshot(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> WorkspaceCodemapBindingEngineGraphIndexRootAccounting? {
            accounting().graphIndexRoots.first { $0.rootEpoch == rootEpoch }
        }

        func debugSimulateGraphIndexWorkerExitForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            reason: WorkspaceCodemapGraphIndexWorkerCompletionReason
        ) {
            guard var job = graphIndexJobs[rootEpoch] else { return }
            let task = job.task
            graphIndexWatchdogTasks.removeValue(forKey: job.id)?.cancel()
            activeGraphIndexJobIDs.remove(job.id)
            cancelGraphIndexAdmission(jobID: job.id)
            job.workerID = nil
            job.task = nil
            job.lastWorkerCompletionReason = reason
            job.workerRestartRequestedReason = nil
            job.workerFinishedUptimeNanoseconds = uptimeNanoseconds()
            job.isQueuedForAdmission = false
            job.isActiveBatch = false
            job.resources = .zero
            graphIndexJobs[rootEpoch] = job
            task?.cancel()
            recordGraphIndexDebugEvent(
                kind: .graphIndexWorkerFinished,
                rootEpoch: rootEpoch,
                jobID: job.id,
                phase: job.phase,
                reason: graphIndexDebugReason(for: reason)
            )
        }

        func debugInstallNonCooperativeGraphIndexWorkerForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            completionReason: WorkspaceCodemapGraphIndexWorkerCompletionReason = .cancelled
        ) -> Bool {
            guard var job = graphIndexJobs[rootEpoch], job.task == nil else { return false }
            let workerID = UUID()
            let jobID = job.id
            let gate = DebugGraphIndexNonCooperativeWorkerGate()
            debugGraphIndexNonCooperativeWorkerGates[jobID] = gate
            job.workerID = workerID
            job.workerFinishedUptimeNanoseconds = nil
            let task = Task(priority: .utility) { [weak self] in
                await gate.wait()
                guard let self else { return }
                await finishGraphIndexWorker(
                    jobID: jobID,
                    workerID: workerID,
                    rootEpoch: rootEpoch,
                    reason: completionReason
                )
            }
            job.task = task
            graphIndexJobs[rootEpoch] = job
            return true
        }

        func debugSetGraphIndexTerminalPhaseForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            phase: WorkspaceCodemapGraphIndexPhase
        ) -> Bool {
            guard graphIndexJobPhaseIsTerminal(phase),
                  var job = graphIndexJobs[rootEpoch]
            else { return false }
            job.phase = phase
            job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
            graphIndexJobs[rootEpoch] = job
            return true
        }

        func debugDrainNonCooperativeGraphIndexWorkerForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) async -> Bool {
            guard let job = graphIndexJobs[rootEpoch],
                  let gate = debugGraphIndexNonCooperativeWorkerGates[job.id]
            else { return false }
            await gate.release()
            return true
        }

        func debugGraphIndexWorkerRecoveryStateForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (count: UInt64, exhausted: Bool, workerPresent: Bool, watchdogArmed: Bool)? {
            guard let job = graphIndexJobs[rootEpoch] else { return nil }
            return (
                job.workerRecoveryCount,
                job.workerRecoveryExhausted,
                job.task != nil,
                graphIndexWatchdogTasks[job.id] != nil
            )
        }

        func debugGraphIndexManifestRetentionForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (
            stageCount: Int,
            cachedRecordCount: Int,
            stagedRecordCount: Int,
            stagedByteCount: UInt64,
            globalStagedByteCount: UInt64
        )? {
            guard let job = graphIndexJobs[rootEpoch] else { return nil }
            return (
                job.manifestStages.count,
                job.manifestStages.values.reduce(0) { $0 + $1.cachedRecordsByPath.count },
                job.manifestStages.values.reduce(0) { $0 + $1.stagedRecordsByPath.count },
                job.manifestStagedByteCount,
                graphIndexManifestStagedByteCount
            )
        }

        func debugSetGraphIndexLastProgressForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            uptimeNanoseconds: UInt64
        ) {
            guard var job = graphIndexJobs[rootEpoch] else { return }
            job.lastProgressUptimeNanoseconds = uptimeNanoseconds
            graphIndexJobs[rootEpoch] = job
        }

        func debugSetGraphIndexRetryForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            attempt: UInt64
        ) {
            guard var job = graphIndexJobs[rootEpoch] else { return }
            job.phase = .suspendedBusy
            job.retryAttempt = attempt
            job.retry = WorkspaceCodemapGraphIndexRetry(
                attempt: attempt,
                retryAfterMilliseconds: policy.graphIndexRetryMaximumMilliseconds,
                nextEligibleAdmissionUptimeNanoseconds: .max
            )
            graphIndexJobs[rootEpoch] = job
        }

        func debugEvaluateGraphIndexWatchdogForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch,
            nowUptimeNanoseconds: UInt64
        ) -> WorkspaceCodemapGraphIndexWatchdogDisposition {
            guard let job = graphIndexJobs[rootEpoch] else { return .unavailable }
            return evaluateGraphIndexWatchdog(
                jobID: job.id,
                workerID: job.workerID,
                rootEpoch: rootEpoch,
                nowUptimeNanoseconds: nowUptimeNanoseconds
            )
        }

        func debugManifestFailureSnapshot(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (
            counts: [WorkspaceCodemapManifestFailureReason: UInt64],
            lastFailure: WorkspaceCodemapManifestFailureDiagnostic?
        ) {
            (
                debugManifestFailureCountsByRootEpoch[rootEpoch] ?? [:],
                debugLastManifestFailureByRootEpoch[rootEpoch]
            )
        }

        /// Metadata stays independent of manifestWriters until the exact task returns.
        func debugManifestWriterStarted(writerID: UUID, namespace: CodeMapRootManifestNamespace) {
            let (next, overflow) = debugManifestWriterLiveTaskCount.addingReportingOverflow(1)
            debugManifestWriterAccountingComplete = debugManifestWriterAccountingComplete && !overflow
            debugManifestWriterLiveTaskCount = overflow ? .max : next
            guard debugManifestWriterTasks.count < 64 else { return }
            let now = uptimeNanoseconds()
            debugManifestWriterTasks[writerID] = CodemapManifestWriterTaskSnapshot(
                writerID: writerID, namespaceDigest: namespace.storageDigestHex,
                rootEpoch: nil, batchID: nil, origin: nil, phase: "scheduled",
                taskStartedUptimeNanoseconds: now, batchStartedUptimeNanoseconds: nil,
                phaseStartedUptimeNanoseconds: now
            )
        }

        func debugManifestWriterEnded(writerID: UUID) {
            if debugManifestWriterLiveTaskCount > 0 {
                debugManifestWriterLiveTaskCount -= 1
            } else {
                debugManifestWriterAccountingComplete = false
            }
            debugManifestWriterTasks.removeValue(forKey: writerID)
        }

        func debugManifestWriterPhase(
            writerID: UUID, phase: String, batch: ManifestMutationBatch? = nil
        ) {
            guard var task = debugManifestWriterTasks[writerID] else { return }
            let now = uptimeNanoseconds()
            task.phase = phase
            task.phaseStartedUptimeNanoseconds = now
            if let batch {
                task.rootEpoch = batch.workKey.scope.rootEpoch
                task.batchID = batch.id
                task.batchStartedUptimeNanoseconds = now
                switch batch.proof {
                case .session: task.origin = "session"
                case .graphIndex(_, _, .pageCheckpoint): task.origin = "graph_page"
                case .graphIndex(_, _, .enumerationSeal): task.origin = "graph_seal"
                }
            } else if phase == "checking_enabled" {
                task.rootEpoch = nil
                task.batchID = nil
                task.origin = nil
                task.batchStartedUptimeNanoseconds = nil
            }
            debugManifestWriterTasks[writerID] = task
        }

        func debugManifestWriterActivity(rootEpoch: WorkspaceCodemapRootEpoch) -> CodemapManifestWriterActivitySnapshot {
            // Read at most 32 namespace states, never queued items or the blocked manifest store.
            let queues = manifestWriters.prefix(32).map { namespace, writer in
                CodemapManifestWriterQueueSnapshot(
                    namespaceDigest: namespace.storageDigestHex,
                    queuedItemCount: writer.queuedWork.count,
                    deferredTailItemCount: writer.deferredWork.count,
                    deferredHeadWaitingItemCount: writer.deferredHeadBatch?.id != writer.inFlightBatch?.id
                        ? writer.deferredHeadBatch?.items.count ?? 0 : 0,
                    inFlightItemCount: writer.inFlightBatch?.items.count ?? 0,
                    retryPending: writer.retryTask != nil
                )
            }
            let complete = debugManifestWriterAccountingComplete &&
                debugManifestWriterTasks.count <= debugManifestWriterLiveTaskCount
            return CodemapManifestWriterActivitySnapshot(
                engineInstanceID: debugManifestWriterEngineID, rootEpoch: rootEpoch,
                sampledUptimeNanoseconds: uptimeNanoseconds(), liveTaskCount: debugManifestWriterLiveTaskCount,
                namespaceCount: manifestWriters.count, accountingComplete: complete,
                quiescenceConfirmed: complete && debugManifestWriterLiveTaskCount == 0 && manifestWriters.isEmpty,
                omittedLiveTaskCount: max(0, debugManifestWriterLiveTaskCount - debugManifestWriterTasks.count),
                tasks: Array(debugManifestWriterTasks.values), namespaces: queues,
                omittedNamespaceCount: manifestWriters.count - queues.count
            )
        }

        func debugManifestMeasurementSnapshot(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> WorkspaceCodemapManifestMeasurementSnapshot {
            WorkspaceCodemapManifestMeasurementSnapshot(
                byOrigin: debugManifestMeasurementsByRootEpoch[rootEpoch] ?? [:]
            )
        }

        func updateDebugManifestMeasurements(
            rootEpoch: WorkspaceCodemapRootEpoch,
            jobID: UUID?,
            origin: WorkspaceCodemapManifestMeasurementOrigin,
            _ update: (inout WorkspaceCodemapManifestMeasurementAggregate) -> Void
        ) {
            var byOrigin = debugManifestMeasurementsByRootEpoch[rootEpoch] ?? [:]
            var aggregate = byOrigin[origin] ?? WorkspaceCodemapManifestMeasurementAggregate()
            update(&aggregate)
            byOrigin[origin] = aggregate
            debugManifestMeasurementsByRootEpoch[rootEpoch] = byOrigin

            guard origin == .page || origin == .seal,
                  let jobID,
                  var job = graphIndexJobs[rootEpoch],
                  job.id == jobID
            else { return }
            update(&job.manifestMeasurements)
            graphIndexJobs[rootEpoch] = job
        }

        func recordDebugManifestStoreAttempt(
            rootEpoch: WorkspaceCodemapRootEpoch,
            jobID: UUID?,
            origin: WorkspaceCodemapManifestMeasurementOrigin,
            retryKind: WorkspaceCodemapManifestMeasurementRetryKind,
            mutationByteCount: UInt64,
            attempt: CodeMapRootManifestDebugAttemptMetrics,
            succeeded: Bool
        ) {
            guard roots[rootEpoch] != nil else { return }
            updateDebugManifestMeasurements(
                rootEpoch: rootEpoch,
                jobID: jobID,
                origin: origin
            ) { aggregate in
                aggregate.recordStoreAttempt(
                    attempt,
                    mutationByteCount: mutationByteCount,
                    succeeded: succeeded,
                    retryKind: retryKind
                )
            }
        }

        func debugManifestAuthoritySnapshot(
            rootEpoch: WorkspaceCodemapRootEpoch,
            pipelineIdentity: CodeMapPipelineIdentity
        ) -> (
            current: CodeMapRootManifestAuthority,
            observedPredecessor: CodeMapRootManifestAuthority?
        )? {
            guard case let .eligible(session)? = roots[rootEpoch],
                  let gitPipeline = session.pipelines[pipelineIdentity]?.git
            else { return nil }
            return (gitPipeline.authority, gitPipeline.previouslyObservedManifestAuthority)
        }

        func debugGraphIndexAdmissionSnapshot(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (
            metrics: [String: UInt64],
            queueWaitMilliseconds: [UInt64]
        ) {
            let current = accounting()
            let queueWaitMilliseconds = debugGraphIndexQueueWaitMillisecondsByRootEpoch[
                rootEpoch
            ] ?? []
            return (
                [
                    "hold_count": UInt64(debugGraphIndexAdmissionHolds.values.count(where: {
                        $0.rootEpoch == rootEpoch
                    })),
                    "queue_wait_sample_ordinal":
                        debugGraphIndexQueueWaitSampleOrdinalByRootEpoch[rootEpoch] ?? 0,
                    "queued_graph_index_batch_count": UInt64(current.queuedGraphIndexBatchCount),
                    "active_graph_index_batch_count": UInt64(current.activeGraphIndexBatchCount),
                    "capability_resolutions": current.counters.capabilityResolutions,
                    "capability_retries": current.counters.capabilityRetries,
                    "classifications": current.counters.classifications,
                    "clean_classifications": current.counters.cleanClassifications,
                    "worktree_classifications": current.counters.worktreeClassifications,
                    "locator_fast_paths": current.counters.locatorFastPaths,
                    "cas_fast_paths": current.counters.casFastPaths,
                    "builds": current.counters.builds,
                    "materializations": current.counters.materializations,
                    "materialized_bytes": current.counters.materializedBytes,
                    "published_artifact_graph_index_cas_hits":
                        current.counters.publishedArtifactGraphIndexCASHits,
                    "published_artifact_locator_cas_hits":
                        current.counters.publishedArtifactLocatorCASHits,
                    "published_artifact_lookup_misses": current.counters.publishedArtifactLookupMisses,
                    "graph_index_envelope_hits": current.counters.graphIndexEnvelopeHits,
                    "graph_index_envelope_stale": current.counters.graphIndexEnvelopeStale,
                    "graph_index_envelope_invalid": current.counters.graphIndexEnvelopeInvalid,
                    "graph_index_terminal_record_hits": current.counters.graphIndexTerminalRecordHits,
                    "graph_index_locator_misses": current.counters.graphIndexLocatorMisses,
                    "graph_index_locator_corruptions": current.counters.graphIndexLocatorCorruptions,
                    "graph_index_cas_misses": current.counters.graphIndexCASMisses,
                    "graph_index_artifact_builds_joined": current.counters.graphIndexArtifactBuildsJoined,
                    "graph_index_artifact_builds_started": current.counters.graphIndexArtifactBuildsStarted,
                    "graph_index_artifact_builds_completed": current.counters.graphIndexArtifactBuildsCompleted,
                    "manifest_writes": current.counters.manifestWrites,
                    "manifest_write_batches": current.counters.manifestWriteBatches,
                    "manifest_write_retries": current.counters.manifestWriteRetries,
                    "manifest_write_items": current.counters.manifestWriteItems,
                    "manifest_write_batch_bytes": current.counters.manifestWriteBatchBytes,
                    "manifest_write_coalesced_items": current.counters.manifestWriteCoalescedItems,
                    "manifest_writer_peak_queued_items": current.counters.manifestWriterPeakQueuedItems,
                    "graph_index_page_manifest_loads": current.counters.graphIndexPageManifestLoads,
                    "graph_index_page_manifest_submissions":
                        current.counters.graphIndexPageManifestSubmissions,
                    "graph_index_page_manifest_waits": current.counters.graphIndexPageManifestWaits,
                    "graph_index_page_manifest_writes": current.counters.graphIndexPageManifestWrites,
                    "graph_index_page_manifest_snapshot_record_volume":
                        current.counters.graphIndexPageManifestSnapshotRecordVolume,
                    "graph_index_page_manifest_snapshot_byte_volume":
                        current.counters.graphIndexPageManifestSnapshotByteVolume,
                    "graph_index_seal_manifest_submissions":
                        current.counters.graphIndexSealManifestSubmissions,
                    "graph_index_seal_manifest_waits": current.counters.graphIndexSealManifestWaits,
                    "graph_index_seal_manifest_writes": current.counters.graphIndexSealManifestWrites,
                    "graph_index_seal_manifest_authority_resubmissions":
                        current.counters.graphIndexSealManifestAuthorityResubmissions,
                    "graph_index_seal_manifest_snapshot_record_volume":
                        current.counters.graphIndexSealManifestSnapshotRecordVolume,
                    "graph_index_seal_manifest_snapshot_byte_volume":
                        current.counters.graphIndexSealManifestSnapshotByteVolume,
                    "failures": current.counters.failures,
                    "manifest_failures": current.counters.manifestFailures,
                    "busy_rejections": current.counters.busyRejections,
                    "graph_index_batches_started": current.counters.graphIndexBatchesStarted,
                    "graph_index_batches_queued": current.counters.graphIndexBatchesQueued,
                    "graph_index_runs_started": current.counters.graphIndexRunsStarted,
                    "graph_index_changes_published": current.counters.graphIndexChangesPublished,
                    "graph_index_catalog_pages": current.counters.graphIndexCatalogPages,
                    "graph_index_catalog_candidates": current.counters.graphIndexCatalogCandidates,
                    "graph_index_budget_rejections": current.counters.graphIndexBudgetRejections,
                    "retained_path_bytes": current.graphIndexResources.retainedPathBytes,
                    "retained_source_bytes": current.graphIndexResources.retainedSourceBytes,
                    "retained_graph_index_bytes": current.graphIndexResources.retainedGraphIndexBytes,
                    "staged_graph_bytes": current.graphIndexResources.stagedGraphBytes,
                    "resident_graph_bytes": current.graphIndexResources.residentGraphBytes,
                    "queued_manifest_mutation_bytes": current.graphIndexResources.queuedManifestMutationBytes,
                    "limit_retained_path_bytes":
                        policy.maximumGraphIndexCatalogPagePathByteCount *
                        UInt64(policy.maximumActiveGraphIndexBatchCount),
                    "limit_retained_source_bytes": policy.maximumRetainedSourceByteCount,
                    "limit_retained_graph_index_bytes": policy.maximumRetainedGraphIndexByteCount,
                    "limit_staged_graph_bytes": policy.maximumStagedGraphIndexGraphByteCount,
                    "limit_resident_graph_bytes": WorkspaceCodemapSelectionGraphSizePolicy.initial.maxBytes,
                    "limit_queued_manifest_mutation_bytes":
                        policy.maximumQueuedGraphIndexManifestMutationByteCount
                ],
                queueWaitMilliseconds
            )
        }
    #endif

    #if DEBUG
        func graphIndexCursorFingerprint(
            _ cursor: WorkspaceCodemapGraphIndexCatalogCursor
        ) -> String {
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in cursor.standardizedRelativePath.utf8 {
                hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
            }
            for byte in cursor.fileID.uuidString.utf8 {
                hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
            }
            return String(format: "%016llx", hash)
        }

        func recordGraphIndexDebugEvent(
            kind: WorkspaceCodemapBindingEngineHookKind,
            rootEpoch: WorkspaceCodemapRootEpoch,
            jobID: UUID? = nil,
            phase: WorkspaceCodemapGraphIndexPhase? = nil,
            numericValue: UInt64 = 0,
            retryAfterMilliseconds: UInt64? = nil,
            reason: WorkspaceCodemapGraphIndexDebugReason? = nil
        ) {
            let now = uptimeNanoseconds()
            let job = graphIndexJobs[rootEpoch]
            let cursor = job?.cursor ?? job?.lastProcessedCursor
            let orderedQueue = graphIndexAdmissionQueue.sorted { left, right in
                let leftAdmission = graphIndexRootLastAdmission[left.rootEpoch] ?? 0
                let rightAdmission = graphIndexRootLastAdmission[right.rootEpoch] ?? 0
                if leftAdmission != rightAdmission { return leftAdmission < rightAdmission }
                if left.enqueueOrdinal != right.enqueueOrdinal {
                    return left.enqueueOrdinal < right.enqueueOrdinal
                }
                return rootEpochPrecedes(left.rootEpoch, right.rootEpoch)
            }
            let queuePosition = job.map { current in
                orderedQueue.firstIndex { $0.jobID == current.id }.map { $0 + 1 }
            } ?? nil
            debugGraphIndexEventRing.append(WorkspaceCodemapGraphIndexDebugEventDraft(
                uptimeNanoseconds: now,
                kind: kind,
                rootEpoch: rootEpoch,
                jobID: jobID ?? job?.id,
                phase: phase ?? job?.phase,
                workerPresent: job.map { $0.task != nil },
                isQueuedForAdmission: job?.isQueuedForAdmission,
                queuePosition: queuePosition,
                isActiveBatch: job?.isActiveBatch,
                drainingBatchCount: drainingGraphIndexRootEpochs.values.count(where: {
                    $0 == rootEpoch
                }),
                admissionWaitAgeMilliseconds: job?.admissionWaitStartUptimeNanoseconds.map {
                    now >= $0 ? (now - $0) / 1_000_000 : 0
                },
                phaseAgeMilliseconds: job.map {
                    now >= $0.phaseEnteredUptimeNanoseconds
                        ? (now - $0.phaseEnteredUptimeNanoseconds) / 1_000_000
                        : 0
                },
                lastProgressAgeMilliseconds: job.map {
                    now >= $0.lastProgressUptimeNanoseconds
                        ? (now - $0.lastProgressUptimeNanoseconds) / 1_000_000
                        : 0
                },
                pageOrdinal: job?.progress.catalogPageCount,
                cursorFingerprint: cursor.map(graphIndexCursorFingerprint),
                numericValue: numericValue,
                projectedSupportedCandidateTotal: job?.lastProjectedSupportedCandidateTotal,
                processedCandidateCount: job?.progress.counts.processedCandidateCount,
                candidateCount: job?.inBatchProgress?.candidateCount,
                completedCandidateCount: job?.inBatchProgress?.resolvedCandidateCount,
                retryAttempt: job?.retryAttempt,
                retryAfterMilliseconds: retryAfterMilliseconds ?? job?.retry?.retryAfterMilliseconds,
                reason: reason,
                manifestFailureReason: nil,
                manifestFailureOperation: nil,
                currentAuthorityGeneration: nil,
                observedPredecessorAuthorityGeneration: nil,
                manifestAttemptStartedUptimeNanoseconds: nil,
                manifestAttemptCompletedUptimeNanoseconds: nil,
                manifestAttemptDurationNanoseconds: nil,
                manifestMeasurementOrigin: nil,
                manifestMeasurementRetryKind: nil,
                manifestMutationByteCount: nil,
                manifestStoreAttempt: nil
            ))
        }

        func recordManifestWriteDebugEvent(
            kind: WorkspaceCodemapBindingEngineHookKind,
            rootEpoch: WorkspaceCodemapRootEpoch,
            currentAuthorityGeneration: UInt64,
            observedPredecessorAuthorityGeneration: UInt64?,
            attemptStartedUptimeNanoseconds: UInt64,
            attemptCompletedUptimeNanoseconds: UInt64,
            failure: WorkspaceCodemapManifestFailureDiagnostic?
        ) {
            if let failure {
                var counts = debugManifestFailureCountsByRootEpoch[rootEpoch] ?? [:]
                counts[failure.reason] = addingSaturating(counts[failure.reason] ?? 0, 1)
                debugManifestFailureCountsByRootEpoch[rootEpoch] = counts
                debugLastManifestFailureByRootEpoch[rootEpoch] = failure
            }
            debugGraphIndexEventRing.append(WorkspaceCodemapGraphIndexDebugEventDraft(
                uptimeNanoseconds: attemptCompletedUptimeNanoseconds,
                kind: kind,
                rootEpoch: rootEpoch,
                jobID: graphIndexJobs[rootEpoch]?.id,
                phase: graphIndexJobs[rootEpoch]?.phase,
                workerPresent: graphIndexJobs[rootEpoch].map { $0.task != nil },
                isQueuedForAdmission: graphIndexJobs[rootEpoch]?.isQueuedForAdmission,
                queuePosition: nil,
                isActiveBatch: graphIndexJobs[rootEpoch]?.isActiveBatch,
                drainingBatchCount: nil,
                admissionWaitAgeMilliseconds: nil,
                phaseAgeMilliseconds: nil,
                lastProgressAgeMilliseconds: nil,
                pageOrdinal: graphIndexJobs[rootEpoch]?.progress.catalogPageCount,
                cursorFingerprint: nil,
                numericValue: 1,
                projectedSupportedCandidateTotal:
                graphIndexJobs[rootEpoch]?.lastProjectedSupportedCandidateTotal,
                processedCandidateCount: graphIndexJobs[rootEpoch]?.progress.counts.processedCandidateCount,
                candidateCount: graphIndexJobs[rootEpoch]?.inBatchProgress?.candidateCount,
                completedCandidateCount: graphIndexJobs[rootEpoch]?.inBatchProgress?.resolvedCandidateCount,
                retryAttempt: nil,
                retryAfterMilliseconds: nil,
                reason: nil,
                manifestFailureReason: failure?.reason,
                manifestFailureOperation: failure?.operation,
                currentAuthorityGeneration: currentAuthorityGeneration,
                observedPredecessorAuthorityGeneration: observedPredecessorAuthorityGeneration,
                manifestAttemptStartedUptimeNanoseconds: attemptStartedUptimeNanoseconds,
                manifestAttemptCompletedUptimeNanoseconds: attemptCompletedUptimeNanoseconds,
                manifestAttemptDurationNanoseconds: elapsedNanoseconds(
                    from: attemptStartedUptimeNanoseconds,
                    to: attemptCompletedUptimeNanoseconds
                ),
                manifestMeasurementOrigin: nil,
                manifestMeasurementRetryKind: nil,
                manifestMutationByteCount: nil,
                manifestStoreAttempt: nil
            ))
        }

        func recordManifestStoreAttemptDebugEvent(
            rootEpoch: WorkspaceCodemapRootEpoch,
            jobID: UUID?,
            origin: WorkspaceCodemapManifestMeasurementOrigin,
            retryKind: WorkspaceCodemapManifestMeasurementRetryKind,
            mutationByteCount: UInt64,
            attempt: CodeMapRootManifestDebugAttemptMetrics,
            succeeded: Bool
        ) {
            if attempt.published {
                switch origin {
                case .page:
                    addToCounter(
                        \.graphIndexPageManifestSnapshotRecordVolume,
                        attempt.outputSnapshotRecordCount
                    )
                    addToCounter(
                        \.graphIndexPageManifestSnapshotByteVolume,
                        attempt.outputSnapshotEncodedByteCount
                    )
                case .seal:
                    addToCounter(
                        \.graphIndexSealManifestSnapshotRecordVolume,
                        attempt.outputSnapshotRecordCount
                    )
                    addToCounter(
                        \.graphIndexSealManifestSnapshotByteVolume,
                        attempt.outputSnapshotEncodedByteCount
                    )
                case .adoption, .demand:
                    break
                }
            }
            recordDebugManifestStoreAttempt(
                rootEpoch: rootEpoch,
                jobID: jobID,
                origin: origin,
                retryKind: retryKind,
                mutationByteCount: mutationByteCount,
                attempt: attempt,
                succeeded: succeeded
            )
            let job = graphIndexJobs[rootEpoch]
            debugGraphIndexEventRing.append(WorkspaceCodemapGraphIndexDebugEventDraft(
                uptimeNanoseconds: attempt.completedUptimeNanoseconds,
                kind: .manifestStoreAttempt,
                rootEpoch: rootEpoch,
                jobID: jobID ?? job?.id,
                phase: job?.phase,
                workerPresent: job.map { $0.task != nil },
                isQueuedForAdmission: job?.isQueuedForAdmission,
                queuePosition: nil,
                isActiveBatch: job?.isActiveBatch,
                drainingBatchCount: nil,
                admissionWaitAgeMilliseconds: nil,
                phaseAgeMilliseconds: nil,
                lastProgressAgeMilliseconds: nil,
                pageOrdinal: job?.progress.catalogPageCount,
                cursorFingerprint: nil,
                numericValue: 1,
                projectedSupportedCandidateTotal: job?.lastProjectedSupportedCandidateTotal,
                processedCandidateCount: job?.progress.counts.processedCandidateCount,
                candidateCount: job?.inBatchProgress?.candidateCount,
                completedCandidateCount: job?.inBatchProgress?.resolvedCandidateCount,
                retryAttempt: nil,
                retryAfterMilliseconds: nil,
                reason: nil,
                manifestFailureReason: nil,
                manifestFailureOperation: nil,
                currentAuthorityGeneration: nil,
                observedPredecessorAuthorityGeneration: nil,
                manifestAttemptStartedUptimeNanoseconds: attempt.startedUptimeNanoseconds,
                manifestAttemptCompletedUptimeNanoseconds: attempt.completedUptimeNanoseconds,
                manifestAttemptDurationNanoseconds: attempt.totalDurationNanoseconds,
                manifestMeasurementOrigin: origin,
                manifestMeasurementRetryKind: retryKind,
                manifestMutationByteCount: mutationByteCount,
                manifestStoreAttempt: attempt
            ))
        }

        func elapsedNanoseconds(from start: UInt64, to end: UInt64) -> UInt64 {
            end >= start ? end - start : 0
        }

        func graphIndexDebugReason(
            _ kind: WorkspaceCodemapBindingEngineHookKind
        ) -> WorkspaceCodemapGraphIndexDebugReason? {
            switch kind {
            case .graphIndexRunScheduled: .scheduled
            case .graphIndexBatchQueued: .queued
            case .graphIndexBatchStarted: .admitted
            case .graphIndexRetry: .retry
            case .graphIndexRootOvertake: .rootOvertake
            case .graphIndexExplicitOvertake: .explicitOvertake
            case .graphIndexCoverageCancelled, .graphIndexBatchCancelled: .cancelled
            case .graphIndexCoverageSuperseded: .superseded
            case .graphIndexBudget: .budgetLimited
            case .graphIndexCoverageComplete: .complete
            case .graphIndexPhaseEntered: .phaseEntered
            case .graphIndexPageAccepted: .pageAccepted
            case .graphIndexCheckpointed: .checkpointed
            case .graphIndexWorkerFinished: .workerFinished
            default: nil
            }
        }
    #endif
}
