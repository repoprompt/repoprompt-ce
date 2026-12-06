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
    func classifyCandidates(
        session: Session,
        relativePaths: [String]
    ) async -> GitBlobIdentityBatch {
        incrementCounter(\.classifications)
        switch session.capability {
        case .git:
            return await identityService.classify(
                workspaceRoot: session.registration.capabilityRequest.loadedRootURL,
                relativePaths: relativePaths
            )
        case .filesystem:
            guard let evidence = await capabilityService.filesystemClassificationEvidence(
                for: session.capability
            ) else {
                return GitBlobIdentityBatch(
                    objectFormat: nil,
                    classifications: [],
                    retriedAfterInstability: false,
                    failure: .filesystemProofUnavailable
                )
            }
            return await identityService.classifyFilesystem(
                evidence: evidence,
                relativePaths: relativePaths
            )
        }
    }

    /// Common per-candidate classification validation.
    ///
    /// Both modes must agree on the loaded-root-relative path. Only Git additionally requires the
    /// translated repository-relative path; a filesystem classification carrying Git coordinates or
    /// claiming `oidEligible` is a mismatch, never an accelerated path.
    func classificationBinding(
        _ classification: GitBlobIdentityClassification,
        session: Session,
        expectedRelativePath: String
    ) -> ClassificationBinding? {
        guard classification.relativePath == expectedRelativePath else { return nil }
        switch session.capability {
        case let .git(gitCapability):
            guard let repositoryRelativePath = classification.repositoryRelativePath,
                  repositoryRelativePath == repositoryPath(
                      loadedRootRelativePath: expectedRelativePath,
                      prefix: gitCapability.repositoryRelativeLoadedRootPrefix
                  )
            else { return nil }
            return .git(repositoryRelativePath: repositoryRelativePath)
        case .filesystem:
            guard classification.repositoryRelativePath == nil else { return nil }
            if case .oidEligible = classification.outcome { return nil }
            return .filesystem
        }
    }

    /// Root currentness for serving paths, yielding the validated root authority.
    ///
    /// Git reuses its existing per-demand checks and performs no new Git discovery here. Filesystem
    /// roots revalidate one bounded root proof through the capability actor; a changed binding
    /// fences serving first and then reports through the existing catalog route.
    ///
    /// Actor isolation does not survive the capability await, so the captured session is
    /// re-established afterwards. Without that, a validation started for one session could revoke
    /// the replacement installed while this worker was suspended, or report a success that belongs
    /// to a session nobody is serving any more.
    func validatedRootAuthority(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> SessionAuthorityExpectation? {
        guard case let .eligible(session)? = roots[rootEpoch] else { return nil }
        let expectation = SessionAuthorityExpectation(
            sessionID: session.id,
            rootAuthority: session.capability.rootAuthority
        )
        guard case .filesystem = session.capability else { return expectation }
        let registration = session.registration
        let validation = await capabilityService.revalidateRootAuthority(
            capability: session.capability
        )
        guard sessionIsCurrent(expectation, rootEpoch: rootEpoch) else { return nil }
        switch validation {
        case .current:
            return expectation
        case .changed:
            // Prevent serving and late publication before reporting. The invalidation names the
            // validated session, and the report names its registration, so neither can act on a
            // replacement for the same root epoch. Cleanup stays owned by the store's existing
            // cleanup flight, so this never awaits the calling worker's own drain.
            _ = await invalidateRootAuthority(
                rootEpoch: rootEpoch,
                reason: .authorityChanged,
                expecting: expectation
            )
            await catalogClient.reportRootAuthorityInvalidated(registration)
            return nil
        case .unavailable:
            return nil
        }
    }

    func sessionIsCurrent(
        _ expectation: SessionAuthorityExpectation,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        guard case let .eligible(session)? = roots[rootEpoch],
              session.id == expectation.sessionID,
              session.capability.rootAuthority == expectation.rootAuthority
        else { return false }
        return true
    }

    func rootAuthorityIsCurrent(rootEpoch: WorkspaceCodemapRootEpoch) async -> Bool {
        await validatedRootAuthority(rootEpoch: rootEpoch) != nil
    }

    /// Serving validation for consumers that already hold a root-local selection graph.
    ///
    /// A retained graph actor keeps answering from its committed snapshot after indexing finishes,
    /// so structure and automatic-selection queries validate the root binding at their own serving
    /// boundary instead of relying on graph-indexing work that may no longer be running.
    func rootAuthorityIsCurrentForServing(rootEpoch: WorkspaceCodemapRootEpoch) async -> Bool {
        await rootAuthorityIsCurrent(rootEpoch: rootEpoch)
    }

    func ensurePipeline(
        rootEpoch: WorkspaceCodemapRootEpoch,
        language: LanguageType
    ) throws -> CodeMapPipelineIdentity {
        guard case var .eligible(session)? = roots[rootEpoch] else {
            throw WorkspaceCodemapBindingEngineProviderError.unconfigured
        }
        let pipelineIdentity = try SyntaxManager.shared.pipelineIdentity(
            for: language,
            decoderPolicy: .workspaceAutomaticV1
        )
        if let existing = session.pipelines[pipelineIdentity] {
            guard existing.language == language else {
                throw WorkspaceCodemapBindingEngineProviderError.unconfigured
            }
            return pipelineIdentity
        }
        // Pipeline identity is common to both source modes; only Git creates manifest state.
        let manifest: PipelineManifest
        switch session.capability {
        case let .git(gitCapability):
            let namespace = try CodeMapRootManifestNamespace(
                capability: gitCapability,
                pipelineIdentity: pipelineIdentity
            )
            manifest = try .git(GitPipelineManifest(
                namespace: namespace,
                authority: CodeMapRootManifestAuthority(
                    namespace: namespace,
                    token: gitCapability.repositoryAuthority
                ),
                previouslyObservedManifestAuthority: nil,
                manifestRecords: [:],
                automaticSelectionCandidateRecords: [:],
                manifestState: .miss,
                manifestLoadStarted: false,
                manifestLoadFinished: false,
                manifestRevision: 0,
                persistedManifestRevision: 0,
                pendingManifestChanges: [:]
            ))
        case .filesystem:
            manifest = .notApplicable
        }
        session.pipelines[pipelineIdentity] = PipelineSession(
            id: UUID(),
            language: language,
            pipelineIdentity: pipelineIdentity,
            manifest: manifest
        )
        roots[rootEpoch] = .eligible(session)
        return pipelineIdentity
    }

    func canAdmit(
        _ demand: WorkspaceCodemapBindingDemand,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        let rootRequests = activeRequests.values.filter { $0.rootEpoch == rootEpoch }
        let ownerRequests = rootRequests.filter { $0.publicOwner == demand.owner }
        let owners = Set(rootRequests.map(\.publicOwner))
        let sourceBytes = UInt64(policy.maximumValidatedWorktreeByteCount)
        let graphIndexUsage = graphIndexSourceUsage(rootEpoch: rootEpoch)
        let rootSourceBytes = rootRequests.reduce(graphIndexUsage.rootBytes) {
            addingSaturating($0, $1.reservedSourceBytes)
        }
        let ownerSourceBytes = ownerRequests.reduce(UInt64(0)) {
            addingSaturating($0, $1.reservedSourceBytes)
        }
        let globalSourceBytes = activeRequests.values.reduce(graphIndexUsage.globalBytes) {
            addingSaturating($0, $1.reservedSourceBytes)
        }
        return activeRequests.count < policy.maximumActiveRequestCount &&
            rootRequests.count < policy.maximumActiveRequestCountPerRoot &&
            ownerRequests.count < policy.maximumActiveRequestCountPerOwner &&
            activeRequests.count < policy.maximumActiveTaskCount &&
            rootRequests.count < policy.maximumActiveTaskCountPerRoot &&
            ownerRequests.count < policy.maximumActiveTaskCountPerOwner &&
            addingSaturating(activeRequests.count, graphIndexUsage.globalMaterializationCount) <
            policy.maximumConcurrentMaterializationCount &&
            addingSaturating(rootRequests.count, graphIndexUsage.rootMaterializationCount) <
            policy.maximumConcurrentMaterializationCountPerRoot &&
            ownerRequests.count < policy.maximumConcurrentMaterializationCountPerOwner &&
            (owners.contains(demand.owner) || owners.count < policy.maximumOwnerCountPerRoot) &&
            addingSaturating(globalSourceBytes, sourceBytes) <= policy.maximumRetainedSourceByteCount &&
            addingSaturating(rootSourceBytes, sourceBytes) <= policy.maximumRetainedSourceByteCountPerRoot &&
            addingSaturating(ownerSourceBytes, sourceBytes) <= policy.maximumRetainedSourceByteCountPerOwner
    }

    func graphIndexSourceUsage(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> (
        rootBytes: UInt64,
        globalBytes: UInt64,
        rootMaterializationCount: Int,
        globalMaterializationCount: Int
    ) {
        var rootBytes: UInt64 = 0
        var globalBytes: UInt64 = 0
        var rootMaterializationCount = 0
        var globalMaterializationCount = 0
        for job in graphIndexJobs.values where job.resources.retainedSourceBytes > 0 {
            globalBytes = addingSaturating(globalBytes, job.resources.retainedSourceBytes)
            globalMaterializationCount = addingSaturating(globalMaterializationCount, 1)
            if job.rootEpoch == rootEpoch {
                rootBytes = addingSaturating(rootBytes, job.resources.retainedSourceBytes)
                rootMaterializationCount = addingSaturating(rootMaterializationCount, 1)
            }
        }
        for (jobID, resources) in drainingGraphIndexResources where resources.retainedSourceBytes > 0 {
            globalBytes = addingSaturating(globalBytes, resources.retainedSourceBytes)
            globalMaterializationCount = addingSaturating(globalMaterializationCount, 1)
            if drainingGraphIndexRootEpochs[jobID] == rootEpoch {
                rootBytes = addingSaturating(rootBytes, resources.retainedSourceBytes)
                rootMaterializationCount = addingSaturating(rootMaterializationCount, 1)
            }
        }
        return (rootBytes, globalBytes, rootMaterializationCount, globalMaterializationCount)
    }

    func canQueue(
        _ demand: WorkspaceCodemapBindingDemand,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        let rootCount = queuedRequests.values.count(where: { $0.rootEpoch == rootEpoch })
        let ownerCount = queuedRequests.values.count(where: {
            $0.rootEpoch == rootEpoch && $0.demand.owner == demand.owner
        })
        return queuedRequests.count < policy.maximumQueuedRequestCount &&
            rootCount < policy.maximumQueuedRequestCountPerRoot &&
            ownerCount < policy.maximumQueuedRequestCountPerOwner
    }

    func startRequest(
        requestID: UUID,
        demand: WorkspaceCodemapBindingDemand,
        context: ValidatedDemandContext,
        continuation: CheckedContinuation<WorkspaceCodemapBindingDemandResult, Never>?
    ) {
        guard let pipeline = context.session.pipelines[context.pipelineIdentity] else {
            continuation?.resume(returning: .rejected(.staleCompletion))
            return
        }
        let sourceBytes = UInt64(policy.maximumValidatedWorktreeByteCount)
        activeRequests[requestID] = ActiveRequest(
            id: requestID,
            rootEpoch: context.rootEpoch,
            demand: demand,
            publicOwner: demand.owner,
            relativePath: demand.identity.standardizedRelativePath,
            sessionID: context.session.id,
            sessionGeneration: context.session.generation,
            pipelineIdentity: context.pipelineIdentity,
            pipelineSessionID: pipeline.id,
            rootAuthority: context.session.capability.rootAuthority,
            reservedSourceBytes: sourceBytes,
            overlayOwner: nil,
            preflight: nil,
            ticket: nil,
            task: nil,
            continuation: continuation,
            cancelled: false
        )
        recordAdmission(demand: demand, rootEpoch: context.rootEpoch)
        // Explicit demand requests preserve the caller's priority; background/prefetch work runs at utility priority.
        let requestTaskPriority: TaskPriority? = demand.priority == .demand ? nil : .utility
        let task = Task(priority: requestTaskPriority) { await self.executeRequest(requestID: requestID) }
        guard var request = activeRequests[requestID] else {
            task.cancel()
            return
        }
        request.task = task
        activeRequests[requestID] = request
    }

    func recordAdmission(
        demand: WorkspaceCodemapBindingDemand,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        ensureAdmissionOrdinalCapacity()
        if let next = addingChecked(nextAdmissionOrdinal, 1) {
            let ordinal = nextAdmissionOrdinal
            nextAdmissionOrdinal = next
            rootLastAdmission[rootEpoch] = ordinal
            ownerLastAdmission[OwnerKey(rootEpoch: rootEpoch, owner: demand.owner)] = ordinal
        }
        switch demand.priority {
        case .demand, .explicit:
            if consecutiveDemandAdmissions < policy.maximumConsecutiveDemandAdmissions {
                consecutiveDemandAdmissions += 1
            }
        case .background:
            consecutiveDemandAdmissions = 0
        }
    }

    func scheduleQueuedRequests() {
        defer { pruneAdmissionHistory() }
        while true {
            var madeProgress = false
            for requestID in queueOrder {
                guard let queued = queuedRequests[requestID] else { continue }
                switch validateDemand(queued.demand) {
                case let .result(result):
                    queuedRequests.removeValue(forKey: requestID)
                    queueOrder.removeAll { $0 == requestID }
                    queued.continuation?.resume(returning: result)
                    madeProgress = true
                case .valid:
                    continue
                }
            }
            if madeProgress {
                continue
            }
            guard let requestID = selectQueuedRequest(),
                  let queued = queuedRequests.removeValue(forKey: requestID)
            else { return }
            queueOrder.removeAll { $0 == requestID }
            guard case let .valid(context) = validateDemand(queued.demand) else {
                queued.continuation?.resume(returning: .rejected(.staleCompletion))
                continue
            }
            startRequest(
                requestID: requestID,
                demand: queued.demand,
                context: context,
                continuation: queued.continuation
            )
        }
    }

    func selectQueuedRequest() -> UUID? {
        let eligible = queueOrder.compactMap { queuedRequests[$0] }.filter {
            canAdmit($0.demand, rootEpoch: $0.rootEpoch)
        }
        guard !eligible.isEmpty else { return nil }
        let hasDemand = eligible.contains { $0.demand.priority == .demand }
        let hasExplicit = eligible.contains { $0.demand.priority == .explicit }
        let preferredPriority: CodeMapArtifactBuildPriority = if hasDemand {
            .demand
        } else if hasExplicit {
            .explicit
        } else {
            .background
        }
        return eligible.filter { $0.demand.priority == preferredPriority }.min { lhs, rhs in
            let leftRoot = rootLastAdmission[lhs.rootEpoch] ?? 0
            let rightRoot = rootLastAdmission[rhs.rootEpoch] ?? 0
            if leftRoot != rightRoot {
                return leftRoot < rightRoot
            }
            let leftOwner = ownerLastAdmission[
                OwnerKey(rootEpoch: lhs.rootEpoch, owner: lhs.demand.owner)
            ] ?? 0
            let rightOwner = ownerLastAdmission[
                OwnerKey(rootEpoch: rhs.rootEpoch, owner: rhs.demand.owner)
            ] ?? 0
            if leftOwner != rightOwner {
                return leftOwner < rightOwner
            }
            return lhs.enqueueOrdinal < rhs.enqueueOrdinal
        }?.id
    }

    func ensureQueueOrdinalCapacity() {
        guard nextQueueOrdinal == .max else { return }
        var ordinal: UInt64 = 1
        for requestID in queueOrder {
            guard var request = queuedRequests[requestID] else { continue }
            request.enqueueOrdinal = ordinal
            queuedRequests[requestID] = request
            guard let next = addingChecked(ordinal, 1) else { return }
            ordinal = next
        }
        nextQueueOrdinal = ordinal
    }

    func ensureAdmissionOrdinalCapacity() {
        guard nextAdmissionOrdinal == .max else { return }
        pruneAdmissionHistory()
        var rootOrdinal: UInt64 = 1
        for (key, _) in rootLastAdmission.sorted(by: { lhs, rhs in
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            let left = lhs.key.rootID.uuidString + lhs.key.rootLifetimeID.uuidString
            let right = rhs.key.rootID.uuidString + rhs.key.rootLifetimeID.uuidString
            return left < right
        }) {
            rootLastAdmission[key] = rootOrdinal
            guard let next = addingChecked(rootOrdinal, 1) else { return }
            rootOrdinal = next
        }
        var ownerOrdinal: UInt64 = 1
        for (key, _) in ownerLastAdmission.sorted(by: { lhs, rhs in
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            let left = lhs.key.rootEpoch.rootID.uuidString +
                lhs.key.rootEpoch.rootLifetimeID.uuidString + lhs.key.owner.rawValue.uuidString
            let right = rhs.key.rootEpoch.rootID.uuidString +
                rhs.key.rootEpoch.rootLifetimeID.uuidString + rhs.key.owner.rawValue.uuidString
            return left < right
        }) {
            ownerLastAdmission[key] = ownerOrdinal
            guard let next = addingChecked(ownerOrdinal, 1) else { return }
            ownerOrdinal = next
        }
        var graphIndexOrdinal: UInt64 = 1
        for (key, _) in graphIndexRootLastAdmission.sorted(by: { lhs, rhs in
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            let left = lhs.key.rootID.uuidString + lhs.key.rootLifetimeID.uuidString
            let right = rhs.key.rootID.uuidString + rhs.key.rootLifetimeID.uuidString
            return left < right
        }) {
            graphIndexRootLastAdmission[key] = graphIndexOrdinal
            graphIndexOrdinal = addingChecked(graphIndexOrdinal, 1) ?? .max
        }
        nextAdmissionOrdinal = max(rootOrdinal, max(ownerOrdinal, graphIndexOrdinal))
    }

    func pruneAdmissionHistory() {
        var retainedRoots = Set(activeRequests.values.map(\.rootEpoch))
        retainedRoots.formUnion(queuedRequests.values.map(\.rootEpoch))
        retainedRoots.formUnion(adoptionReservations.keys.map(\.rootEpoch))
        retainedRoots.formUnion(retainedAdoptions.keys.map(\.rootEpoch))
        rootLastAdmission = rootLastAdmission.filter { retainedRoots.contains($0.key) }

        var retainedOwners = Set(activeRequests.values.map {
            OwnerKey(rootEpoch: $0.rootEpoch, owner: $0.publicOwner)
        })
        retainedOwners.formUnion(queuedRequests.values.map {
            OwnerKey(rootEpoch: $0.rootEpoch, owner: $0.demand.owner)
        })
        ownerLastAdmission = ownerLastAdmission.filter { retainedOwners.contains($0.key) }
        if activeRequests.isEmpty, queuedRequests.isEmpty {
            consecutiveDemandAdmissions = 0
        }
    }

    func executeRequest(requestID: UUID) async {
        let result: WorkspaceCodemapBindingDemandResult
        do {
            result = try await processRequest(requestID: requestID)
        } catch is CancellationError {
            result = .cancelled
        } catch GitBlobSourceMaterializationError.oversized {
            result = .unavailable(.oversized)
        } catch let error as CodeMapArtifactBuildCoordinatorError {
            if case let .busy(retryAfterMilliseconds) = error {
                if let request = activeRequests[requestID] {
                    recordBusy(request.rootEpoch)
                }
                result = .busy(retryAfterMilliseconds: retryAfterMilliseconds)
            } else {
                if let request = activeRequests[requestID] {
                    recordFailure(request.rootEpoch)
                }
                result = .unavailable(.transient)
            }
        } catch {
            if let request = activeRequests[requestID] {
                recordFailure(request.rootEpoch)
            }
            result = .unavailable(.transient)
        }
        await finishRequest(requestID: requestID, result: result, cancelOverlay: true)
    }

    func processRequest(
        requestID: UUID
    ) async throws -> WorkspaceCodemapBindingDemandResult {
        guard let initialRequest = currentRequest(requestID) else { throw CancellationError() }
        await prepareManifestForRequest(initialRequest)
        guard let request = currentRequest(requestID),
              case let .eligible(session)? = roots[request.rootEpoch],
              session.pipelines[request.pipelineIdentity]?.id == request.pipelineSessionID
        else { throw CancellationError() }
        try Task.checkCancellation()
        let batch = await classifyCandidates(
            session: session,
            relativePaths: [request.relativePath]
        )
        try Task.checkCancellation()
        guard let current = currentRequest(requestID) else { throw CancellationError() }
        if batch.failure == .filesystemProofUnavailable {
            // The root proof could not be re-established for this batch. That is transient work to
            // retry, not a permanent classification mismatch for this candidate.
            emit(.classificationUnavailable, rootEpoch: current.rootEpoch)
            return .unavailable(.transient)
        }
        guard batch.failure == nil,
              batch.classifications.count == 1,
              let classification = batch.classifications.first,
              let binding = classificationBinding(
                  classification,
                  session: session,
                  expectedRelativePath: current.relativePath
              )
        else {
            emit(.classificationUnavailable, rootEpoch: current.rootEpoch)
            return .rejected(.classificationMismatch)
        }
        switch classification.outcome {
        case .unavailable:
            return .unavailable(.missing)
        case .securityExcluded:
            return .unavailable(.securityExcluded)
        case .unsupported:
            return .unavailable(.nonRegular)
        case .oidEligible, .requiresValidatedWorktreeBytes:
            break
        }

        let sourceAuthority = await capabilityService.makeSourceAuthority(
            capability: session.capability,
            observedRootEpoch: current.rootEpoch,
            observedRootAuthority: session.capability.rootAuthority,
            candidateRootRelativePath: current.relativePath,
            observedPathGeneration: current.demand.pathGeneration,
            currentPathGeneration: current.demand.pathGeneration,
            observedIngressGeneration: current.demand.ingressGeneration,
            currentIngressGeneration: session.registration.ingressGeneration
        )
        try Task.checkCancellation()
        guard let current = currentRequest(requestID) else { throw CancellationError() }
        guard let sourceAuthority else { return .rejected(.sourceAuthorityUnavailable) }
        guard case var .eligible(latest)? = roots[current.rootEpoch], latest.id == current.sessionID else {
            return .rejected(.staleCompletion)
        }
        latest.pathGenerations[current.relativePath] = current.demand.pathGeneration
        roots[current.rootEpoch] = .eligible(latest)

        let preflightDisposition = await preflightOverlayDemand(requestID: requestID)
        let preflight: WorkspaceCodemapLiveDemandPreflightTicket
        switch preflightDisposition {
        case let .reserved(ticket):
            preflight = ticket
        case let .result(result):
            return result
        }

        switch classification.outcome {
        case let .oidEligible(blobOID):
            guard let pipeline = latest.pipelines[current.pipelineIdentity],
                  let repositoryRelativePath = binding.repositoryRelativePath
            else {
                return .rejected(.staleCompletion)
            }
            incrementCounter(\.cleanClassifications)
            emit(.classificationClean, rootEpoch: current.rootEpoch)
            return try await processCleanRequest(
                requestID: requestID,
                session: latest,
                pipeline: pipeline,
                classification: classification,
                repositoryRelativePath: repositoryRelativePath,
                blobOID: blobOID,
                sourceAuthority: sourceAuthority,
                preflight: preflight
            )
        case let .requiresValidatedWorktreeBytes(reason):
            incrementCounter(\.worktreeClassifications)
            emit(.classificationWorktree, rootEpoch: current.rootEpoch)
            return try await processWorktreeRequest(
                requestID: requestID,
                reason: reason,
                sourceAuthority: sourceAuthority,
                preflight: preflight
            )
        case .unavailable, .securityExcluded, .unsupported:
            preconditionFailure("Unavailable classifications return before source authority capture.")
        }
    }

    func prepareManifestForRequest(_ request: ActiveRequest) async {
        // Filesystem demands skip straight to source resolution: there is no manifest to adopt.
        guard case let .eligible(session)? = roots[request.rootEpoch],
              let pipeline = session.pipelines[request.pipelineIdentity],
              pipeline.id == request.pipelineSessionID,
              let gitPipeline = pipeline.git,
              !gitPipeline.manifestLoadFinished
        else { return }

        switch request.demand.priority {
        case .demand:
            incrementCounter(\.demandManifestAdoptionBypasses)
        case .explicit, .background:
            incrementCounter(\.demandManifestAdoptionWaits)
            await ensureManifestAdoption(
                rootEpoch: request.rootEpoch,
                pipelineIdentity: request.pipelineIdentity
            )
        }
    }

    func processCleanRequest(
        requestID: UUID,
        session: Session,
        pipeline: PipelineSession,
        classification: GitBlobIdentityClassification,
        repositoryRelativePath: String,
        blobOID: GitBlobOID,
        sourceAuthority: WorkspaceCodemapSourceAuthorityToken,
        preflight: WorkspaceCodemapLiveDemandPreflightTicket
    ) async throws -> WorkspaceCodemapBindingDemandResult {
        guard let request = currentRequest(requestID) else { throw CancellationError() }
        guard let gitCapability = session.capability.gitCapability else {
            return .rejected(.sourceAuthorityUnavailable)
        }
        let locator = GitBlobCodeMapLocatorIdentity(
            repositoryNamespace: gitCapability.repositoryNamespace,
            blobOID: blobOID,
            pipelineIdentity: pipeline.pipelineIdentity
        )
        guard let expectation = WorkspaceCodemapSourceExpectation.cleanGitBlob(
            bindingIdentity: request.demand.identity,
            locatorIdentity: locator,
            sourceAuthority: sourceAuthority
        ), let token = WorkspaceCodemapArtifactRequestToken.issue(
            identity: request.demand.identity,
            requestGeneration: request.demand.requestGeneration,
            catalogGeneration: request.demand.catalogGeneration,
            sourceExpectation: expectation
        ) else { return .rejected(.sourceAuthorityUnavailable) }
        let admission = await beginOverlayDemand(
            requestID: requestID,
            token: token,
            preflight: preflight
        )
        switch admission {
        case let .result(result): return result
        case let .ticket(ticket):
            guard let current = currentRequest(requestID) else { throw CancellationError() }
            let manifestRecord = pipeline.git?.manifestRecords[repositoryRelativePath].flatMap {
                $0.locatorIdentity == locator ? $0 : nil
            }
            let resolved = try await Self.resolveClean(
                runtime: runtime,
                materializationService: materializationService,
                capability: gitCapability,
                language: current.demand.language,
                locator: locator,
                manifestRecord: manifestRecord,
                ownerID: current.demand.owner.rawValue,
                priority: current.demand.priority
            )
            return try await publishResolution(
                requestID: requestID,
                ticket: ticket,
                token: token,
                resolved: resolved,
                repositoryRelativePath: repositoryRelativePath,
                gitMode: gitMode(classification),
                isClean: true
            )
        }
    }

    func processWorktreeRequest(
        requestID: UUID,
        reason: GitBlobValidatedWorktreeReason,
        sourceAuthority: WorkspaceCodemapSourceAuthorityToken,
        preflight: WorkspaceCodemapLiveDemandPreflightTicket
    ) async throws -> WorkspaceCodemapBindingDemandResult {
        guard let request = currentRequest(requestID) else { throw CancellationError() }
        let validated: ValidatedRawFileContentSnapshot
        do {
            validated = try await sourceReader.read(
                request.demand.identity,
                sourceAuthority.acceptedPostPathFingerprint,
                policy.maximumValidatedWorktreeByteCount,
                request.demand.owner.rawValue
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch FileSystemError.fileTooLarge {
            return .unavailable(.oversized)
        } catch {
            return .unavailable(.transient)
        }
        try Task.checkCancellation()
        guard let current = currentRequest(requestID) else { throw CancellationError() }
        incrementCounter(\.validatedWorktreeReads)
        addToCounter(\.validatedWorktreeBytes, UInt64(validated.data.count))
        let source = CodeMapSourceSnapshot(validatedContent: validated)
        let input: CodeMapArtifactBuildInput
        do {
            input = try CodeMapArtifactBuildInput(source: source, language: current.demand.language)
        } catch {
            recordFailure(current.rootEpoch)
            return .unavailable(.transient)
        }
        guard let expectation = WorkspaceCodemapSourceExpectation.validatedWorktree(
            bindingIdentity: current.demand.identity,
            source: source,
            expectedArtifactKey: input.artifactKey,
            classificationReason: reason,
            sourceAuthority: sourceAuthority
        ), let token = WorkspaceCodemapArtifactRequestToken.issue(
            identity: current.demand.identity,
            requestGeneration: current.demand.requestGeneration,
            catalogGeneration: current.demand.catalogGeneration,
            sourceExpectation: expectation
        ) else { return .rejected(.sourceAuthorityUnavailable) }
        let admission = await beginOverlayDemand(
            requestID: requestID,
            token: token,
            preflight: preflight
        )
        switch admission {
        case let .result(result): return result
        case let .ticket(ticket):
            guard let latest = currentRequest(requestID) else { throw CancellationError() }
            let coordinatorResult = try await runtime.coordinator.resolve(CodeMapArtifactBuildRequest(
                ownerID: latest.demand.owner.rawValue,
                priority: latest.demand.priority,
                target: .source(input)
            ))
            guard case let .ready(resolution) = coordinatorResult else {
                throw CodeMapArtifactBuildCoordinatorError.casVerificationFailed
            }
            return try await publishResolution(
                requestID: requestID,
                ticket: ticket,
                token: token,
                resolved: ResolvedArtifact(
                    resolution: resolution,
                    association: nil,
                    materializedByteCount: 0,
                    performedBuild: resolution.buildProvenance != .notNeeded,
                    locatorFastPath: false,
                    casFastPath: resolution.buildProvenance == .notNeeded
                ),
                repositoryRelativePath: nil,
                gitMode: nil,
                isClean: false
            )
        }
    }

    enum OverlayPreflight {
        case reserved(WorkspaceCodemapLiveDemandPreflightTicket)
        case result(WorkspaceCodemapBindingDemandResult)
    }

    func preflightOverlayDemand(requestID: UUID) async -> OverlayPreflight {
        guard var request = currentRequest(requestID) else { return .result(.cancelled) }
        let overlayOwner = WorkspaceCodemapLiveDemandOwner(rawValue: requestID)
        request.overlayOwner = overlayOwner
        activeRequests[requestID] = request
        let disposition = await overlay.preflightDemand(
            owner: overlayOwner,
            identity: request.demand.identity,
            pipelineIdentity: request.pipelineIdentity,
            requestGeneration: request.demand.requestGeneration,
            catalogGeneration: request.demand.catalogGeneration
        )
        guard var current = currentRequest(requestID) else {
            if case let .reserved(ticket) = disposition {
                _ = await overlay.cancelDemandPreflight(ticket)
            }
            return .result(.cancelled)
        }
        switch disposition {
        case let .reserved(ticket):
            current.preflight = ticket
            activeRequests[requestID] = current
            return .reserved(ticket)
        case let .ready(snapshot):
            return .result(.alreadyReady(snapshot))
        case .busy:
            recordBusy(current.rootEpoch)
            return .result(.busy(retryAfterMilliseconds: nil))
        case .rejected:
            return .result(.rejected(.overlayRejected))
        }
    }

    enum OverlayAdmission {
        case ticket(WorkspaceCodemapLiveDemandTicket)
        case result(WorkspaceCodemapBindingDemandResult)
    }

    func beginOverlayDemand(
        requestID: UUID,
        token: WorkspaceCodemapArtifactRequestToken,
        preflight: WorkspaceCodemapLiveDemandPreflightTicket
    ) async -> OverlayAdmission {
        guard var request = currentRequest(requestID) else { return .result(.cancelled) }
        let overlayOwner = WorkspaceCodemapLiveDemandOwner(rawValue: requestID)
        request.overlayOwner = overlayOwner
        activeRequests[requestID] = request
        var disposition = await overlay.beginDemand(
            owner: overlayOwner,
            token: token,
            preflight: preflight
        )
        if var afterAdmission = activeRequests[requestID] {
            afterAdmission.preflight = nil
            activeRequests[requestID] = afterAdmission
        }
        if case let .queued(reservation) = disposition {
            guard currentRequest(requestID) != nil else {
                _ = await overlay.cancelDemandReservation(owner: overlayOwner, reservation: reservation)
                return .result(.cancelled)
            }
            disposition = await overlay.resumeDemand(owner: overlayOwner, reservation: reservation)
            if case .queued = disposition {
                _ = await overlay.cancelDemandReservation(owner: overlayOwner, reservation: reservation)
            }
        }
        guard var current = currentRequest(requestID) else {
            switch disposition {
            case let .started(ticket), let .joined(ticket):
                _ = await overlay.cancelDemand(owner: overlayOwner, ticket: ticket)
            default:
                break
            }
            return .result(.cancelled)
        }
        switch disposition {
        case let .started(ticket), let .joined(ticket):
            current.ticket = ticket
            activeRequests[requestID] = current
            return .ticket(ticket)
        case let .ready(snapshot):
            return .result(.alreadyReady(snapshot))
        case .queued, .busy:
            recordBusy(current.rootEpoch)
            return .result(.busy(retryAfterMilliseconds: nil))
        case .rejected:
            return .result(.rejected(.overlayRejected))
        }
    }

    func publishResolution(
        requestID: UUID,
        ticket: WorkspaceCodemapLiveDemandTicket,
        token: WorkspaceCodemapArtifactRequestToken,
        resolved: ResolvedArtifact,
        repositoryRelativePath: String?,
        gitMode: CodeMapRootManifestGitMode?,
        isClean: Bool
    ) async throws -> WorkspaceCodemapBindingDemandResult {
        try Task.checkCancellation()
        guard let request = currentRequest(requestID) else { throw CancellationError() }
        if resolved.performedBuild {
            incrementCounter(\.builds)
            emit(.build, rootEpoch: request.rootEpoch, artifact: resolved.resolution.handle.key)
        }
        if resolved.locatorFastPath {
            incrementCounter(\.locatorFastPaths)
            emit(.locatorFastPath, rootEpoch: request.rootEpoch, artifact: resolved.resolution.handle.key)
        }
        if resolved.casFastPath {
            incrementCounter(\.casFastPaths)
            emit(.casFastPath, rootEpoch: request.rootEpoch, artifact: resolved.resolution.handle.key)
        }
        if resolved.materializedByteCount > 0 {
            incrementCounter(\.materializations)
            addToCounter(\.materializedBytes, resolved.materializedByteCount)
            emit(.materialization, rootEpoch: request.rootEpoch, numericValue: resolved.materializedByteCount)
        }
        let completion: WorkspaceCodemapArtifactCompletion? = if isClean, let association = resolved.association {
            WorkspaceCodemapArtifactCompletion.cleanGitBlob(
                token: token,
                language: request.demand.language,
                association: association
            )
        } else {
            WorkspaceCodemapArtifactCompletion.validatedWorktree(
                token: token,
                language: request.demand.language,
                outcome: resolved.resolution.handle.outcome
            )
        }
        guard let completion else { return .rejected(.staleCompletion) }
        let lease = try await runtime.coordinator.acquireLease(for: resolved.resolution)
        try Task.checkCancellation()
        guard currentRequest(requestID) != nil else {
            await lease.close()
            throw CancellationError()
        }
        let accepted = await overlay.acceptCompletion(ticket: ticket, completion: completion, lease: lease)
        guard var latest = currentRequest(requestID) else {
            switch accepted {
            case .busy, .rejected:
                await lease.close()
            case .accepted, .acceptedUnavailable, .exactDuplicate:
                break
            }
            throw CancellationError()
        }
        switch accepted {
        case let .accepted(snapshot):
            latest.ticket = nil
            activeRequests[requestID] = latest
            incrementCounter(\.overlayReadyPublications)
            emit(.overlayReady, rootEpoch: request.rootEpoch, artifact: completion.artifactKey)
            if let repositoryRelativePath, let gitMode, let association = resolved.association {
                await persistCleanCompletionAfterOverlayPublication(
                    rootEpoch: request.rootEpoch,
                    pipelineIdentity: request.pipelineIdentity,
                    identity: request.demand.identity,
                    repositoryRelativePath: repositoryRelativePath,
                    gitMode: gitMode,
                    association: association,
                    bindingGeneration: request.demand.requestGeneration,
                    pathGeneration: request.demand.pathGeneration
                )
            }
            guard currentRequest(requestID) != nil else { throw CancellationError() }
            return .ready(snapshot)
        case let .exactDuplicate(snapshot):
            latest.ticket = nil
            activeRequests[requestID] = latest
            incrementCounter(\.overlayExactDuplicateCompletions)
            emit(.overlayExactDuplicate, rootEpoch: request.rootEpoch, artifact: completion.artifactKey)
            guard currentRequest(requestID) != nil else { throw CancellationError() }
            return .alreadyReady(snapshot)
        case let .acceptedUnavailable(outcome):
            latest.ticket = nil
            activeRequests[requestID] = latest
            incrementCounter(\.overlayUnavailablePublications)
            emit(.overlayUnavailable, rootEpoch: request.rootEpoch, artifact: completion.artifactKey)
            if let repositoryRelativePath, let gitMode, let association = resolved.association {
                await persistCleanCompletionAfterOverlayPublication(
                    rootEpoch: request.rootEpoch,
                    pipelineIdentity: request.pipelineIdentity,
                    identity: request.demand.identity,
                    repositoryRelativePath: repositoryRelativePath,
                    gitMode: gitMode,
                    association: association,
                    bindingGeneration: request.demand.requestGeneration,
                    pathGeneration: request.demand.pathGeneration
                )
            }
            guard currentRequest(requestID) != nil else { throw CancellationError() }
            return .unavailable(.terminalArtifact(outcome))
        case .busy:
            await lease.close()
            recordBusy(request.rootEpoch)
            return .busy(retryAfterMilliseconds: nil)
        case .rejected:
            await lease.close()
            incrementCounter(\.staleCompletionDrops)
            emit(.staleDrop, rootEpoch: request.rootEpoch)
            return .rejected(.staleCompletion)
        }
    }

    func currentRequest(_ requestID: UUID) -> ActiveRequest? {
        guard let request = activeRequests[requestID], !request.cancelled,
              case let .eligible(session)? = roots[request.rootEpoch],
              session.id == request.sessionID,
              session.generation == request.sessionGeneration,
              session.pipelines[request.pipelineIdentity]?.id == request.pipelineSessionID,
              session.registration.catalogGeneration == request.demand.catalogGeneration,
              session.capability.rootAuthority == request.rootAuthority
        else { return nil }
        let pathGeneration = session.pathGenerations[request.relativePath]
            ?? request.demand.pathGeneration
        guard pathGeneration == request.demand.pathGeneration,
              session.registration.ingressGeneration == request.demand.ingressGeneration
        else { return nil }
        return request
    }

    func finishRequest(
        requestID: UUID,
        result: WorkspaceCodemapBindingDemandResult,
        cancelOverlay: Bool
    ) async {
        guard let request = activeRequests.removeValue(forKey: requestID) else {
            if drainingRequestTasks.removeValue(forKey: requestID) != nil {
                scheduleQueuedRequests()
            }
            return
        }
        if let preflight = request.preflight {
            _ = await overlay.cancelDemandPreflight(preflight)
        }
        if cancelOverlay, let owner = request.overlayOwner, let ticket = request.ticket {
            _ = await overlay.cancelDemand(owner: owner, ticket: ticket)
        }
        request.continuation?.resume(returning: request.cancelled ? .cancelled : result)
        scheduleQueuedRequests()
        scheduleGraphIndexAdmissions()
    }

    static func resolveClean(
        runtime: CodeMapArtifactRuntime,
        materializationService: GitBlobSourceMaterializationService,
        capability: GitCodemapRootCapability,
        language: LanguageType,
        locator: GitBlobCodeMapLocatorIdentity,
        manifestRecord: CodeMapRootManifestRecord?,
        ownerID: UUID,
        priority: CodeMapArtifactBuildPriority
    ) async throws -> ResolvedArtifact {
        switch try await resolveCleanFastPath(
            runtime: runtime,
            locator: locator,
            manifestRecord: manifestRecord,
            ownerID: ownerID,
            priority: priority
        ) {
        case let .ready(resolved):
            resolved
        case .miss:
            try await materializeAndResolveClean(
                runtime: runtime,
                materializationService: materializationService,
                capability: capability,
                language: language,
                locator: locator,
                ownerID: ownerID,
                priority: priority
            )
        }
    }

    static func resolveCleanFastPath(
        runtime: CodeMapArtifactRuntime,
        locator: GitBlobCodeMapLocatorIdentity,
        manifestRecord: CodeMapRootManifestRecord?,
        ownerID: UUID,
        priority: CodeMapArtifactBuildPriority
    ) async throws -> CleanArtifactFastPathResult {
        if let manifestRecord,
           case let .ready(resolution) = try await runtime.coordinator.resolve(
               CodeMapArtifactBuildRequest(
                   ownerID: ownerID,
                   priority: priority,
                   target: .artifactKey(manifestRecord.artifactKey)
               )
           )
        {
            let association = try VerifiedGitBlobCodeMapLocatorAssociation.revalidatePersisted(
                identity: locator,
                artifactKey: manifestRecord.artifactKey,
                casHandle: resolution.handle
            )
            return .ready(ResolvedArtifact(
                resolution: resolution,
                association: association,
                materializedByteCount: 0,
                performedBuild: false,
                locatorFastPath: false,
                casFastPath: true
            ))
        }
        switch try await runtime.coordinator.resolve(
            CodeMapArtifactBuildRequest(ownerID: ownerID, priority: priority, target: .locator(locator))
        ) {
        case let .ready(resolution):
            let association = try VerifiedGitBlobCodeMapLocatorAssociation.revalidatePersisted(
                identity: locator,
                artifactKey: resolution.handle.key,
                casHandle: resolution.handle
            )
            return .ready(ResolvedArtifact(
                resolution: resolution,
                association: association,
                materializedByteCount: 0,
                performedBuild: false,
                locatorFastPath: true,
                casFastPath: true
            ))
        case let .miss(miss):
            return .miss(miss)
        }
    }

    static func materializeAndResolveClean(
        runtime: CodeMapArtifactRuntime,
        materializationService: GitBlobSourceMaterializationService,
        capability: GitCodemapRootCapability,
        language: LanguageType,
        locator: GitBlobCodeMapLocatorIdentity,
        ownerID: UUID,
        priority: CodeMapArtifactBuildPriority
    ) async throws -> ResolvedArtifact {
        let validated = try await materializationService.materialize(
            capability: capability,
            blobOID: locator.blobOID
        )
        let byteCount = UInt64(validated.rawBytes.count)
        let source = CodeMapSourceSnapshot(validatedGitBlob: validated)
        let input = try CodeMapArtifactBuildInput(
            source: source,
            language: language,
            locatorIdentity: locator
        )
        let result = try await runtime.coordinator.resolve(CodeMapArtifactBuildRequest(
            ownerID: ownerID,
            priority: priority,
            target: .source(input)
        ))
        guard case let .ready(resolution) = result else {
            throw CodeMapArtifactBuildCoordinatorError.casVerificationFailed
        }
        let association = try VerifiedGitBlobCodeMapLocatorAssociation.verify(
            source: source,
            identity: locator,
            artifactKey: input.artifactKey,
            casHandle: resolution.handle
        )
        return ResolvedArtifact(
            resolution: resolution,
            association: association,
            materializedByteCount: byteCount,
            performedBuild: resolution.buildProvenance != .notNeeded,
            locatorFastPath: false,
            casFastPath: resolution.buildProvenance == .notNeeded
        )
    }

    func persistCleanCompletionAfterOverlayPublication(
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        identity: WorkspaceCodemapArtifactBindingIdentity,
        repositoryRelativePath: String,
        gitMode: CodeMapRootManifestGitMode,
        association: VerifiedGitBlobCodeMapLocatorAssociation,
        bindingGeneration: UInt64,
        pathGeneration: UInt64
    ) async {
        await persistCleanCompletion(
            rootEpoch: rootEpoch,
            pipelineIdentity: pipelineIdentity,
            identity: identity,
            repositoryRelativePath: repositoryRelativePath,
            gitMode: gitMode,
            association: association,
            bindingGeneration: bindingGeneration,
            pathGeneration: pathGeneration
        )
    }

    func persistCleanCompletion(
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity,
        identity: WorkspaceCodemapArtifactBindingIdentity,
        repositoryRelativePath: String,
        gitMode: CodeMapRootManifestGitMode,
        association: VerifiedGitBlobCodeMapLocatorAssociation,
        bindingGeneration: UInt64,
        pathGeneration: UInt64
    ) async {
        guard case let .eligible(session)? = roots[rootEpoch],
              let pipeline = session.pipelines[pipelineIdentity],
              let record = try? makeManifestRecord(
                  session: session,
                  pipeline: pipeline,
                  repositoryRelativePath: repositoryRelativePath,
                  gitMode: gitMode,
                  association: association,
                  bindingGeneration: bindingGeneration
              )
        else { return }
        let submission = await submitManifestMutations(
            rootEpoch: rootEpoch,
            pipelineIdentity: pipelineIdentity,
            mutations: [.upsert(record)],
            proof: .session(invalidationGeneration: session.invalidationGeneration),
            retainRecordsInMemory: true
        )
        if case .persisted = submission {
            emit(.manifestWrite, rootEpoch: rootEpoch, artifact: association.artifactKey)
            _ = await catalogClient.publishMarkerReadiness(
                WorkspaceCodemapMarkerReadinessUpdate(
                    rootEpoch: rootEpoch,
                    changes: [
                        WorkspaceCodemapMarkerReadinessChange(
                            fileID: identity.fileID,
                            standardizedRelativePath: identity.standardizedRelativePath,
                            requestGeneration: bindingGeneration,
                            pathGeneration: pathGeneration,
                            state: record.outcome == .ready ? .ready : .unavailable
                        )
                    ]
                )
            )
        }
    }
}
