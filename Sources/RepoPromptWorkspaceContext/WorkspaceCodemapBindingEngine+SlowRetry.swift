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
        var isRechecking = false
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
            graphIndexJobs[rootEpoch]?.wantsImmediateExclusionRecheck = false
            armGraphIndexSlowRetry(job, attempt: 1, immediately: job.wantsImmediateExclusionRecheck)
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
        guard let retry = graphIndexSlowRetries.removeValue(forKey: rootEpoch) else { return }
        // Once admitted the ordinary job cancellation path owns the drain.
        if !retry.isRechecking { retry.task.cancel() }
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
              job.task == nil || retry.isRechecking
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
            // Let cancellation and teardown drain an admitted recheck just like a normal page.
            graphIndexSlowRetries[rootEpoch]?.isRechecking = true
            graphIndexJobs[rootEpoch]?.task = retry.task
            await recheckGraphIndexExclusions(id: id, rootEpoch: rootEpoch)
            guard graphIndexJobs[rootEpoch]?.id == job.id else {
                finishDetachedGraphIndexBatch(jobID: job.id)
                return
            }
            graphIndexJobs[rootEpoch]?.task = nil
            guard graphIndexSlowRetries[rootEpoch]?.id == id else { return }
            graphIndexSlowRetries.removeValue(forKey: rootEpoch)
            guard let current = currentGraphIndexJob(jobID: job.id, rootEpoch: rootEpoch),
                  current.phase == .complete
            else {
                publishGraphIndexExecutionState(rootEpoch: rootEpoch)
                return
            }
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
        var start = 0
        while start < candidates.count {
            guard let (_, job) = currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch),
                  job.phase == .complete,
                  await awaitGraphIndexAdmission(jobID: job.id, rootEpoch: rootEpoch)
            else { return }
            defer {
                clearGraphIndexBatchResources(jobID: job.id, rootEpoch: rootEpoch)
                releaseGraphIndexAdmission(jobID: job.id, rootEpoch: rootEpoch)
            }
            var pathBytes: UInt64 = 0
            var end = start
            while end < candidates.count, end - start < policy.maximumGraphIndexBatchCandidateCount {
                let bytes = UInt64(candidates[end].identity.standardizedRelativePath.utf8.count)
                guard bytes <= policy.maximumGraphIndexCatalogPagePathByteCount - pathBytes else { break }
                pathBytes += bytes
                end += 1
            }
            // Every candidate previously fit a page under this same policy.
            guard end > start else { return }
            switch reserveGraphIndexResources(jobID: job.id, rootEpoch: rootEpoch, retainedPathBytes: pathBytes) {
            case .reserved: break
            case .retry: return
            case let .budget(budget):
                finishGraphIndexForBudget(jobID: job.id, rootEpoch: rootEpoch, budget: budget)
                return
            }
            await recheckGraphIndexExclusionBatch(Array(candidates[start ..< end]), id: id, rootEpoch: rootEpoch)
            start = end
        }
    }

    private func recheckGraphIndexExclusionBatch(
        _ candidates: [WorkspaceCodemapGraphIndexCatalogCandidate],
        id: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        guard await rootAuthorityIsCurrent(rootEpoch: rootEpoch),
              let (_, job) = currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch),
              let catalogToken = job.generation?.catalogToken,
              case let .eligible(session)? = roots[rootEpoch]
        else { return }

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
            case .transient:
                break
            case let .budget(budget):
                finishGraphIndexForBudget(jobID: job.id, rootEpoch: rootEpoch, budget: budget)
                return
            }
        }
        guard !recovered.isEmpty else { return }

        let groups: [GraphIndexChangeGroup]
        switch reserveGraphIndexChangeGroups(recovered, jobID: job.id, rootEpoch: rootEpoch) {
        case let .groups(reserved): groups = reserved
        case .retry: return
        case let .budget(budget):
            finishGraphIndexForBudget(jobID: job.id, rootEpoch: rootEpoch, budget: budget)
            return
        }
        for group in groups {
            guard await rootAuthorityIsCurrent(rootEpoch: rootEpoch),
                  await catalogClient.revalidateGraphIndexCatalogToken(rootEpoch, catalogToken) == .current,
                  currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil
            else { return }
            switch reserveGraphIndexResources(jobID: job.id, rootEpoch: rootEpoch, stagedGraphBytes: group.byteCount) {
            case .reserved: break
            case .retry: return
            case let .budget(budget):
                finishGraphIndexForBudget(jobID: job.id, rootEpoch: rootEpoch, budget: budget)
                return
            }
            defer {
                releaseStagedGraphIndexBytes(jobID: job.id, rootEpoch: rootEpoch, byteCount: group.byteCount)
            }
            let slots = group.entries.compactMap(Self.graphSlot)
            guard slots.count == group.entries.count,
                  await publishGraphIndexSlots(
                      rootEpoch: rootEpoch,
                      catalogToken: catalogToken,
                      slots: slots,
                      catalogSealed: true,
                      enumerationFinished: true
                  ),
                  currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil,
                  await flushSelectionGraph(rootEpoch: rootEpoch),
                  currentGraphIndexSlowRetryJob(id: id, rootEpoch: rootEpoch) != nil
            else { return }
            // The graph is now readable. Report a single exclusion update for the group.
            for entry in group.entries {
                graphIndexFileFaults[rootEpoch]?.removeValue(forKey: entry.identity.fileID)
            }
            publishGraphIndexExecutionState(rootEpoch: rootEpoch)
            await publishGraphIndexMarkerReadiness(group.entries, rootEpoch: rootEpoch)
        }
    }
}
