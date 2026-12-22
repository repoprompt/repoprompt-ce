import Foundation
import RepoPromptPersistence
import RepoPromptVCS

/// Slow retries for stopped roots and rechecks for files left out of a finished graph.
///
/// The timer is deliberately not the index worker: a worker that slept for minutes would trip the
/// no-progress watchdog. A root has at most one timer, and `cancelGraphIndexJob` removes it, which
/// covers pause, unload, teardown, authority changes, global disable and engine shutdown.
extension WorkspaceCodemapBindingEngine {
    struct GraphIndexSlowRetry {
        let id: UUID
        let jobID: UUID
        let attempt: Int
        let nextUptimeNanoseconds: UInt64
        let task: Task<Void, Never>
    }

    /// Called once a worker has finished, when its job may have stopped or left files out.
    func armGraphIndexSlowRetryIfNeeded(jobID: UUID, rootEpoch: WorkspaceCodemapRootEpoch) {
        guard let job = currentGraphIndexJob(jobID: jobID, rootEpoch: rootEpoch), job.task == nil else {
            return
        }
        switch job.phase {
        case .retryExhausted:
            armGraphIndexSlowRetry(job, attempt: job.slowRetryAttempt + 1)
        case .complete where !graphIndexExclusions(rootEpoch: rootEpoch).isEmpty:
            armGraphIndexSlowRetry(job, attempt: 1)
        default:
            break
        }
    }

    private func armGraphIndexSlowRetry(_ job: GraphIndexJob, attempt: Int, immediately: Bool = false) {
        guard !isShuttingDown, !manifestPublicationDisabled else { return }
        let rootEpoch = job.rootEpoch
        graphIndexSlowRetries.removeValue(forKey: rootEpoch)?.task.cancel()
        let id = UUID()
        let delay = immediately ? 0 : slowRetrySchedule.delayNanoseconds(forAttempt: attempt)
        let sleep = slowRetrySchedule.sleep
        let task = Task(priority: .utility) { [weak self] in
            if !immediately {
                do { try await sleep(delay) } catch { return }
            }
            await self?.graphIndexSlowRetryDidFire(id: id, rootEpoch: rootEpoch)
        }
        graphIndexSlowRetries[rootEpoch] = GraphIndexSlowRetry(
            id: id,
            jobID: job.id,
            attempt: attempt,
            nextUptimeNanoseconds: addingSaturating(uptimeNanoseconds(), delay),
            task: task
        )
        publishGraphIndexExecutionState(rootEpoch: rootEpoch)
    }

    func cancelGraphIndexSlowRetry(rootEpoch: WorkspaceCodemapRootEpoch) {
        graphIndexSlowRetries.removeValue(forKey: rootEpoch)?.task.cancel()
    }

    /// Rechecks excluded files now, for an explicit retry on a root that is otherwise complete.
    func recheckGraphIndexExclusionsNow(_ job: GraphIndexJob) {
        armGraphIndexSlowRetry(job, attempt: 1, immediately: true)
    }

    /// The job a slow retry may act on, or nil once it was cancelled, replaced or overtaken.
    private func currentGraphIndexSlowRetryJob(
        id: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> (retry: GraphIndexSlowRetry, job: GraphIndexJob)? {
        guard !Task.isCancelled, !isShuttingDown,
              let retry = graphIndexSlowRetries[rootEpoch], retry.id == id,
              let job = currentGraphIndexJob(jobID: retry.jobID, rootEpoch: rootEpoch),
              job.task == nil
        else { return nil }
        return (retry, job)
    }

    private func graphIndexSlowRetryDidFire(id: UUID, rootEpoch: WorkspaceCodemapRootEpoch) async {
        guard await manifestPublicationIsEnabled(),
              let (retry, job) = currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch)
        else {
            if graphIndexSlowRetries[rootEpoch]?.id == id {
                graphIndexSlowRetries.removeValue(forKey: rootEpoch)
            }
            return
        }
        switch job.phase {
        case .retryExhausted:
            graphIndexSlowRetries.removeValue(forKey: rootEpoch)
            resumeStoppedGraphIndexJob(job, slowRetryAttempt: retry.attempt)
        case .complete:
            await recheckGraphIndexExclusions(id: id, rootEpoch: rootEpoch)
            guard let (_, current) = currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) else {
                return
            }
            graphIndexSlowRetries.removeValue(forKey: rootEpoch)
            if graphIndexExclusions(rootEpoch: rootEpoch).isEmpty {
                publishGraphIndexExecutionState(rootEpoch: rootEpoch)
            } else {
                armGraphIndexSlowRetry(current, attempt: retry.attempt + 1)
            }
        default:
            graphIndexSlowRetries.removeValue(forKey: rootEpoch)
        }
    }

    /// Resumes at the page that failed. The fast budget stays spent, so one failure stops it again;
    /// the root keeps reporting itself as stopped until a page actually succeeds.
    private func resumeStoppedGraphIndexJob(_ stopped: GraphIndexJob, slowRetryAttempt: Int) {
        var job = stopped
        job.slowRetryAttempt = slowRetryAttempt
        job.isSlowRetrying = true
        job.retryAttempt = policy.maximumGraphIndexConsecutiveRetryCount
        job.phase = .scheduled
        job.phaseEnteredUptimeNanoseconds = uptimeNanoseconds()
        job.lastProgressUptimeNanoseconds = uptimeNanoseconds()
        graphIndexJobs[job.rootEpoch] = job
        _ = startGraphIndexWorker(jobID: job.id, rootEpoch: job.rootEpoch, recoveryReason: nil)
    }

    /// Tries every excluded file once and publishes the ones that recovered.
    ///
    /// Only those files are read and published, against the same catalog token the finished job
    /// used, so the rest of the root is not indexed again.
    private func recheckGraphIndexExclusions(id: UUID, rootEpoch: WorkspaceCodemapRootEpoch) async {
        let candidates = (graphIndexFileFaults[rootEpoch] ?? [:]).values
            .filter(\.isExcluded)
            .map(\.candidate)
            .sorted { $0.identity.standardizedRelativePath < $1.identity.standardizedRelativePath }
        let batchSize = policy.maximumGraphIndexBatchCandidateCount
        for start in stride(from: 0, to: candidates.count, by: batchSize) {
            let batch = Array(candidates[start ..< min(start + batchSize, candidates.count)])
            await recheckGraphIndexExclusionBatch(batch, id: id, rootEpoch: rootEpoch)
            guard currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil else { return }
        }
    }

    private func recheckGraphIndexExclusionBatch(
        _ candidates: [WorkspaceCodemapGraphIndexCatalogCandidate],
        id: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        guard let (_, job) = currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch),
              let catalogToken = job.generation?.catalogToken,
              case let .eligible(session)? = roots[rootEpoch]
        else { return }
        defer { clearGraphIndexBatchResources(jobID: job.id, rootEpoch: rootEpoch) }

        let classifications = await classifyCandidates(
            session: session,
            relativePaths: candidates.map(\.identity.standardizedRelativePath)
        )
        guard currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil,
              classifications.failure == nil,
              classifications.classifications.count == candidates.count
        else { return }
        let classificationsByPath = Dictionary(
            uniqueKeysWithValues: classifications.classifications.map { ($0.relativePath, $0) }
        )
        let sourceAuthorities = await graphIndexSourceAuthorities(
            for: candidates,
            classificationsByPath: classificationsByPath,
            session: session,
            job: job
        )
        guard let sourceAuthorities,
              currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil
        else { return }

        var recovered: [WorkspaceCodemapGraphIndexEntry] = []
        for candidate in candidates {
            guard let classification = classificationsByPath[candidate.identity.standardizedRelativePath],
                  let pipelineIdentity = try? ensurePipeline(rootEpoch: rootEpoch, language: candidate.language)
            else { continue }
            let resolution = await resolveGraphIndexCandidate(
                jobID: job.id,
                rootEpoch: rootEpoch,
                candidate: candidate,
                pipelineIdentity: pipelineIdentity,
                classification: classification,
                sourceAuthority: sourceAuthorities[candidate.identity.fileID]
            )
            guard currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil else { return }
            switch resolution {
            case let .entry(entry, _):
                recovered.append(entry)
            case let .fileFault(fault):
                _ = recordGraphIndexFileFault(fault, candidate: candidate, jobID: job.id, rootEpoch: rootEpoch)
            case .transient, .budget:
                break
            }
        }
        guard !recovered.isEmpty else { return }

        let tokenDisposition = await catalogClient.revalidateGraphIndexCatalogToken(rootEpoch, catalogToken)
        guard currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil,
              tokenDisposition == .current
        else { return }
        let slots = recovered.compactMap(Self.graphSlot)
        guard slots.count == recovered.count,
              await publishGraphIndexSlots(
                  rootEpoch: rootEpoch,
                  catalogToken: catalogToken,
                  slots: slots,
                  catalogSealed: true,
                  enumerationFinished: true
              ),
              currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil
        else { return }
        for entry in recovered {
            clearGraphIndexFileFault(fileID: entry.identity.fileID, rootEpoch: rootEpoch)
        }
        await publishGraphIndexMarkerReadiness(recovered, rootEpoch: rootEpoch)
    }
}
