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
    func loadAndAdoptManifest(
        rootEpoch: WorkspaceCodemapRootEpoch,
        attempt: ManifestAdoptionAttempt
    ) async -> ManifestAdoptionOutcome {
        let pipelineIdentity = attempt.scope.pipelineIdentity
        guard attempt.scope.rootEpoch == rootEpoch,
              manifestAdoptionOperations[attempt.scope]?.attempt.operationID == attempt.operationID,
              case let .eligible(initial)? = roots[rootEpoch],
              initial.id == attempt.sessionID,
              initial.generation == attempt.sessionGeneration,
              initial.invalidationGeneration == attempt.invalidationGeneration,
              initial.registration.catalogGeneration == attempt.catalogGeneration,
              initial.capability.gitCapability?.repositoryAuthority == attempt.repositoryAuthority,
              let initialPipeline = initial.pipelines[pipelineIdentity],
              let initialGitPipeline = initialPipeline.git,
              initialPipeline.id == attempt.pipelineSessionID,
              initialGitPipeline.namespace == attempt.namespace,
              initialGitPipeline.authority == attempt.authority,
              initialGitPipeline.manifestRevision == attempt.manifestRevision
        else { return .superseded }
        let pipelineScope = attempt.scope
        guard let ticket = await overlay.beginManifestAdoption(
            rootEpoch: rootEpoch,
            namespace: attempt.namespace
        ),
            case let .eligible(afterTicket)? = roots[rootEpoch],
            afterTicket.id == attempt.sessionID,
            afterTicket.pipelines[pipelineIdentity]?.id == attempt.pipelineSessionID,
            afterTicket.generation == attempt.sessionGeneration,
            afterTicket.invalidationGeneration == attempt.invalidationGeneration
        else { return .retryable }
        let context = ManifestAdoptionContext(
            operationID: attempt.operationID,
            sessionID: attempt.sessionID,
            sessionGeneration: attempt.sessionGeneration,
            invalidationGeneration: attempt.invalidationGeneration,
            pipelineIdentity: pipelineIdentity,
            pipelineSessionID: attempt.pipelineSessionID,
            catalogGeneration: attempt.catalogGeneration,
            repositoryAuthority: attempt.repositoryAuthority,
            namespace: attempt.namespace,
            authority: attempt.authority,
            manifestRevision: attempt.manifestRevision,
            ticket: ticket
        )
        guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else { return .superseded }
        incrementCounter(\.manifestLoads)
        #if DEBUG
            let debugLoadStartedUptimeNanoseconds = uptimeNanoseconds()
            updateDebugManifestMeasurements(
                rootEpoch: rootEpoch,
                jobID: nil,
                origin: .adoption
            ) { $0.add(\.loadCount) }
        #endif
        let load: CodeMapRootManifestLoadResult
        do {
            load = try await runtime.manifestStore.loadCurrentManifest(
                namespace: initialGitPipeline.namespace,
                currentAuthority: initialGitPipeline.authority
            )
        } catch {
            #if DEBUG
                let debugLoadCompletedUptimeNanoseconds = uptimeNanoseconds()
                updateDebugManifestMeasurements(
                    rootEpoch: rootEpoch,
                    jobID: nil,
                    origin: .adoption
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
            guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else { return .superseded }
            updateManifestState(.dirtyRetryRequired, context: context, rootEpoch: rootEpoch)
            incrementCounter(\.manifestFailures)
            emit(.manifestFailure, rootEpoch: rootEpoch)
            return .retryable
        }
        #if DEBUG
            let debugLoadCompletedUptimeNanoseconds = uptimeNanoseconds()
            updateDebugManifestMeasurements(
                rootEpoch: rootEpoch,
                jobID: nil,
                origin: .adoption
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
        guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else { return .superseded }
        switch load {
        case .miss:
            updatePreviouslyObservedManifestAuthority(nil, context: context, rootEpoch: rootEpoch)
        case let .stale(existingAuthority):
            updatePreviouslyObservedManifestAuthority(
                existingAuthority,
                context: context,
                rootEpoch: rootEpoch
            )
        case let .hit(snapshot):
            updatePreviouslyObservedManifestAuthority(
                snapshot.authority,
                context: context,
                rootEpoch: rootEpoch
            )
        }
        if case let .stale(existingAuthority) = load {
            updateManifestState(.miss, context: context, rootEpoch: rootEpoch)
            emit(.manifestLoadMiss, rootEpoch: rootEpoch)
            return .terminal(
                adoptedReadyCount: 0,
                observedStaleAuthority: existingAuthority
            )
        }
        guard case let .hit(snapshot) = load,
              snapshot.records.count <= policy.maximumManifestAdoptionRecordCount
        else {
            updateManifestState(.miss, context: context, rootEpoch: rootEpoch)
            emit(.manifestLoadMiss, rootEpoch: rootEpoch)
            return .terminal(adoptedReadyCount: 0)
        }
        guard let adoptionID = reserveAdoptionRecords(
            snapshot.records.count,
            scope: pipelineScope
        ) else {
            recordBusy(rootEpoch)
            return .retryable
        }
        emit(.manifestLoadHit, rootEpoch: rootEpoch, numericValue: UInt64(snapshot.records.count))

        var prepared: [PreparedManifestAdoption] = []
        var automaticSelectionCandidateRecords: [String: CodeMapRootManifestRecord] = [:]
        let adoptionBatchSize = policy.maximumGraphIndexBatchCandidateCount
        for batchStart in stride(from: 0, to: snapshot.records.count, by: adoptionBatchSize) {
            let batchEnd = min(snapshot.records.count, batchStart + adoptionBatchSize)
            var batchCandidates: [ManifestAdoptionAuthorityCandidate] = []
            batchCandidates.reserveCapacity(batchEnd - batchStart)

            for record in snapshot.records[batchStart ..< batchEnd] {
                guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else {
                    await closePreparedManifestAdoptions(prepared)
                    releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                    return .superseded
                }
                guard let gitCapability = initial.capability.gitCapability,
                      record.locatorIdentity.repositoryNamespace == gitCapability.repositoryNamespace,
                      record.locatorIdentity.blobOID.objectFormat == gitCapability.objectFormat,
                      record.locatorIdentity.pipelineIdentity == initialPipeline.pipelineIdentity,
                      let loadedPath = loadedRootPath(
                          repositoryRelativePath: record.repositoryRelativePath,
                          prefix: gitCapability.repositoryRelativeLoadedRootPrefix
                      ), !loadedPath.isEmpty
                else { continue }
                let candidate = await catalogClient.resolveManifestBinding(rootEpoch, loadedPath)
                guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else {
                    await closePreparedManifestAdoptions(prepared)
                    releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                    return .superseded
                }
                guard let candidate,
                      candidate.identity.rootID == rootEpoch.rootID,
                      candidate.identity.rootLifetimeID == rootEpoch.rootLifetimeID,
                      WorkspaceCodemapRootPathBinding.matches(
                          candidate.identity.standardizedRootPath,
                          authorizedRootURL: initial.registration.capabilityRequest.loadedRootURL
                      ),
                      candidate.identity.standardizedRelativePath == loadedPath,
                      candidate.ingressGeneration == initial.registration.ingressGeneration,
                      candidate.requestGeneration == candidate.pathGeneration,
                      candidate.pathGeneration == record.bindingGeneration
                else { continue }
                batchCandidates.append(ManifestAdoptionAuthorityCandidate(
                    record: record,
                    candidate: candidate,
                    loadedPath: loadedPath
                ))
            }
            guard !batchCandidates.isEmpty else { continue }

            let classificationBatch = await identityService.classify(
                workspaceRoot: initial.registration.capabilityRequest.loadedRootURL,
                relativePaths: batchCandidates.map(\.loadedPath)
            )
            guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else {
                await closePreparedManifestAdoptions(prepared)
                releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                return .superseded
            }
            guard classificationBatch.failure == nil,
                  classificationBatch.classifications.count == batchCandidates.count
            else { continue }

            var authorityCandidates: [ManifestAdoptionAuthorityCandidate] = []
            for (classification, candidate) in zip(
                classificationBatch.classifications,
                batchCandidates
            ) where manifestClassificationMatches(
                classification,
                record: candidate.record,
                candidate: candidate.candidate,
                session: initial
            ) {
                authorityCandidates.append(candidate)
            }
            guard !authorityCandidates.isEmpty else { continue }

            let sourceAuthorities = await capabilityService.makeSourceAuthorities(
                capability: initial.capability,
                observedRootEpoch: rootEpoch,
                observedRootAuthority: initial.capability.rootAuthority,
                candidates: authorityCandidates.map { candidate in
                    WorkspaceCodemapSourceAuthorityRequest(
                        candidateRootRelativePath: candidate.loadedPath,
                        observedPathGeneration: candidate.candidate.pathGeneration,
                        currentPathGeneration: candidate.candidate.pathGeneration,
                        observedIngressGeneration: candidate.candidate.ingressGeneration,
                        currentIngressGeneration: initial.registration.ingressGeneration
                    )
                }
            )
            guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch),
                  sourceAuthorities.count == authorityCandidates.count
            else {
                await closePreparedManifestAdoptions(prepared)
                releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                return .superseded
            }

            for (authorityCandidate, issuedAuthority) in zip(
                authorityCandidates,
                sourceAuthorities
            ) {
                guard let sourceAuthority = issuedAuthority else { continue }
                let record = authorityCandidate.record
                let candidate = authorityCandidate.candidate
                automaticSelectionCandidateRecords[record.repositoryRelativePath] = record

                let coordinatorResult = try? await runtime.coordinator.resolve(
                    CodeMapArtifactBuildRequest(
                        ownerID: rootEpoch.rootLifetimeID,
                        priority: .explicit,
                        target: .artifactKey(record.artifactKey)
                    )
                )
                guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else {
                    await closePreparedManifestAdoptions(prepared)
                    releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                    return .superseded
                }
                guard case let .ready(resolution) = coordinatorResult,
                      let association = try? VerifiedGitBlobCodeMapLocatorAssociation.revalidatePersisted(
                          identity: record.locatorIdentity,
                          artifactKey: record.artifactKey,
                          casHandle: resolution.handle
                      ), let verifiedRecord = try? makeManifestRecord(
                          session: initial,
                          pipeline: initialPipeline,
                          repositoryRelativePath: record.repositoryRelativePath,
                          gitMode: record.gitMode,
                          association: association,
                          bindingGeneration: record.bindingGeneration
                      )
                else { continue }

                guard record.outcome == .ready || record.outcome == .readyNoSymbols else {
                    prepared.append(PreparedManifestAdoption(
                        record: verifiedRecord,
                        candidate: candidate,
                        sourceAuthority: sourceAuthority,
                        association: association,
                        lease: nil
                    ))
                    continue
                }
                guard reserveAdoptionLease(
                    relativePath: candidate.identity.standardizedRelativePath,
                    bytes: resolution.handle.estimatedResidentByteCount,
                    scope: pipelineScope,
                    adoptionID: adoptionID
                ) else {
                    await closePreparedManifestAdoptions(prepared)
                    releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                    recordBusy(rootEpoch)
                    return .retryable
                }
                guard let lease = try? await runtime.coordinator.acquireLease(for: resolution) else {
                    releaseAdoptionLeaseReservation(
                        relativePath: candidate.identity.standardizedRelativePath,
                        scope: pipelineScope,
                        adoptionID: adoptionID
                    )
                    await closePreparedManifestAdoptions(prepared)
                    releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                    return .retryable
                }
                guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else {
                    await lease.close()
                    await closePreparedManifestAdoptions(prepared)
                    releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                    return .superseded
                }
                prepared.append(PreparedManifestAdoption(
                    record: verifiedRecord,
                    candidate: candidate,
                    sourceAuthority: sourceAuthority,
                    association: association,
                    lease: lease
                ))
            }
        }

        guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch) else {
            await closePreparedManifestAdoptions(prepared)
            releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
            return .superseded
        }

        for item in prepared {
            let refreshed = await catalogClient.resolveManifestBinding(
                rootEpoch,
                item.candidate.identity.standardizedRelativePath
            )
            guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch),
                  let refreshed,
                  manifestBindingCandidateMatches(refreshed, item.candidate)
            else {
                await closePreparedManifestAdoptions(prepared)
                releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                if adoptionContextIsCurrent(context, rootEpoch: rootEpoch) {
                    updateManifestState(.dirtyRetryRequired, context: context, rootEpoch: rootEpoch)
                }
                return .retryable
            }
        }

        if !prepared.isEmpty {
            let finalClassification = await identityService.classify(
                workspaceRoot: initial.registration.capabilityRequest.loadedRootURL,
                relativePaths: prepared.map(\.candidate.identity.standardizedRelativePath)
            )
            guard await manifestAdoptionIsCurrent(context, rootEpoch: rootEpoch),
                  finalClassification.failure == nil,
                  finalClassification.classifications.count == prepared.count,
                  zip(finalClassification.classifications, prepared).allSatisfy({
                      manifestClassificationMatches(
                          $0.0,
                          record: $0.1.record,
                          candidate: $0.1.candidate,
                          session: initial
                      )
                  })
            else {
                await closePreparedManifestAdoptions(prepared)
                releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                if adoptionContextIsCurrent(context, rootEpoch: rootEpoch) {
                    updateManifestState(.dirtyRetryRequired, context: context, rootEpoch: rootEpoch)
                }
                return .retryable
            }
        }

        let authoritiesAreCurrent = await capabilityService.revalidateSourceAuthorities(
            capability: initial.capability,
            tokens: prepared.map(\.sourceAuthority)
        )
        guard authoritiesAreCurrent,
              adoptionContextIsCurrent(context, rootEpoch: rootEpoch)
        else {
            await closePreparedManifestAdoptions(prepared)
            releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
            if adoptionContextIsCurrent(context, rootEpoch: rootEpoch) {
                updateManifestState(.dirtyRetryRequired, context: context, rootEpoch: rootEpoch)
            }
            return .retryable
        }

        guard finalizeAdoptionRecordReservation(
            prepared.count,
            scope: pipelineScope,
            adoptionID: adoptionID
        ) else {
            await closePreparedManifestAdoptions(prepared)
            releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
            recordBusy(rootEpoch)
            return .retryable
        }

        var verifiedRecords: [String: CodeMapRootManifestRecord] = [:]
        var pathGenerations: [String: UInt64] = [:]
        var entries: [WorkspaceCodemapLiveManifestAdoptionEntry] = []
        for item in prepared {
            verifiedRecords[item.record.repositoryRelativePath] = item.record
            pathGenerations[item.candidate.identity.standardizedRelativePath] = item.candidate.pathGeneration
            guard let lease = item.lease else { continue }
            guard let expectation = WorkspaceCodemapSourceExpectation.cleanGitBlob(
                bindingIdentity: item.candidate.identity,
                locatorIdentity: item.record.locatorIdentity,
                sourceAuthority: item.sourceAuthority
            ), let token = WorkspaceCodemapArtifactRequestToken.issue(
                identity: item.candidate.identity,
                requestGeneration: item.candidate.requestGeneration,
                catalogGeneration: initial.registration.catalogGeneration,
                sourceExpectation: expectation
            ), let completion = WorkspaceCodemapArtifactCompletion.cleanGitBlob(
                token: token,
                language: initialPipeline.language,
                association: item.association
            ), var binding = WorkspaceCodemapArtifactBinding(pending: token),
            binding.apply(completion) == .accepted
            else {
                await closePreparedManifestAdoptions(prepared)
                releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                updateManifestState(.dirtyRetryRequired, context: context, rootEpoch: rootEpoch)
                return .retryable
            }
            entries.append(WorkspaceCodemapLiveManifestAdoptionEntry(
                record: item.record,
                binding: binding,
                lease: lease
            ))
        }
        let disposition = await overlay.adoptManifest(
            ticket: ticket,
            snapshot: snapshot,
            readyEntries: entries
        )
        let stillCurrent = adoptionContextIsCurrent(context, rootEpoch: rootEpoch)
        switch disposition {
        case let .adopted(count):
            guard stillCurrent,
                  case var .eligible(session)? = roots[rootEpoch],
                  var pipeline = session.pipelines[pipelineIdentity],
                  var gitPipeline = pipeline.git,
                  adoptionReservations[pipelineScope]?.id == adoptionID,
                  let reservation = adoptionReservations.removeValue(forKey: pipelineScope)
            else {
                _ = await overlay.rollbackManifestAdoption(
                    ticket: ticket,
                    manifestGeneration: snapshot.manifestGeneration
                )
                releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
                return .superseded
            }
            gitPipeline.manifestRecords = verifiedRecords
            gitPipeline.automaticSelectionCandidateRecords = automaticSelectionCandidateRecords
            for (path, generation) in pathGenerations {
                session.pathGenerations[path] = generation
            }
            gitPipeline.manifestState = .clean(generation: snapshot.manifestGeneration)
            gitPipeline.persistedManifestRevision = gitPipeline.manifestRevision
            pipeline.git = gitPipeline
            session.pipelines[pipelineIdentity] = pipeline
            roots[rootEpoch] = .eligible(session)
            retainedAdoptions[pipelineScope] = reservation
            pruneAdmissionHistory()
            incrementCounter(\.manifestAdoptions)
            emit(.manifestAdopted, rootEpoch: rootEpoch, numericValue: UInt64(count))
            return .terminal(adoptedReadyCount: count)
        case .exactDuplicate:
            await closeAdoptionEntries(entries)
            releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
            if stillCurrent,
               case var .eligible(session)? = roots[rootEpoch],
               var pipeline = session.pipelines[pipelineIdentity]
            {
                pipeline.git?.automaticSelectionCandidateRecords = automaticSelectionCandidateRecords
                session.pipelines[pipelineIdentity] = pipeline
                roots[rootEpoch] = .eligible(session)
            }
            return .terminal(adoptedReadyCount: 0)
        case .busy, .rejected:
            await closeAdoptionEntries(entries)
            releaseAdoptionReservation(scope: pipelineScope, adoptionID: adoptionID)
            if stillCurrent {
                updateManifestState(.dirtyRetryRequired, context: context, rootEpoch: rootEpoch)
            }
            return .retryable
        }
    }

    func ensureManifestAdoption(
        rootEpoch: WorkspaceCodemapRootEpoch,
        pipelineIdentity: CodeMapPipelineIdentity
    ) async {
        let scope = PipelineScope(rootEpoch: rootEpoch, pipelineIdentity: pipelineIdentity)
        // Filesystem roots never adopt a manifest; there is nothing to load or wait for.
        guard case var .eligible(session)? = roots[rootEpoch],
              let gitCapability = session.capability.gitCapability,
              var pipeline = session.pipelines[pipelineIdentity],
              let gitPipeline = pipeline.git
        else { return }
        if gitPipeline.manifestLoadFinished {
            return
        }
        if let operation = manifestAdoptionOperations[scope] {
            await waitForManifestAdoption(
                scope: scope,
                operationID: operation.attempt.operationID
            )
            return
        }
        let attempt = ManifestAdoptionAttempt(
            operationID: UUID(),
            scope: scope,
            sessionID: session.id,
            sessionGeneration: session.generation,
            invalidationGeneration: session.invalidationGeneration,
            pipelineSessionID: pipeline.id,
            catalogGeneration: session.registration.catalogGeneration,
            repositoryAuthority: gitCapability.repositoryAuthority,
            namespace: gitPipeline.namespace,
            authority: gitPipeline.authority,
            manifestRevision: gitPipeline.manifestRevision
        )
        pipeline.git?.manifestLoadStarted = true
        session.pipelines[pipelineIdentity] = pipeline
        roots[rootEpoch] = .eligible(session)
        let task = Task {
            await self.loadAndAdoptManifest(rootEpoch: rootEpoch, attempt: attempt)
        }
        manifestAdoptionOperations[scope] = ManifestAdoptionOperation(
            attempt: attempt,
            task: task,
            waiters: [:]
        )
        Task { [weak self] in
            let outcome = await task.value
            await self?.completeManifestAdoption(
                scope: scope,
                operationID: attempt.operationID,
                outcome: outcome
            )
        }
        await waitForManifestAdoption(scope: scope, operationID: attempt.operationID)
    }

    func waitForManifestAdoption(
        scope: PipelineScope,
        operationID: UUID
    ) async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled,
                      var operation = manifestAdoptionOperations[scope],
                      operation.attempt.operationID == operationID
                else {
                    continuation.resume()
                    return
                }
                operation.waiters[waiterID] = continuation
                manifestAdoptionOperations[scope] = operation
            }
        } onCancel: {
            Task {
                await self.detachManifestAdoptionWaiter(
                    scope: scope,
                    operationID: operationID,
                    waiterID: waiterID
                )
            }
        }
    }

    func detachManifestAdoptionWaiter(
        scope: PipelineScope,
        operationID: UUID,
        waiterID: UUID
    ) {
        guard var operation = manifestAdoptionOperations[scope],
              operation.attempt.operationID == operationID,
              let waiter = operation.waiters.removeValue(forKey: waiterID)
        else { return }
        manifestAdoptionOperations[scope] = operation
        waiter.resume()
    }

    func manifestPipelineIsVirgin(
        scope: PipelineScope,
        session: Session,
        pipeline: PipelineSession
    ) -> Bool {
        guard let gitPipeline = pipeline.git,
              gitPipeline.manifestRevision == 0,
              gitPipeline.persistedManifestRevision == 0,
              gitPipeline.pendingManifestChanges.isEmpty,
              gitPipeline.manifestRecords.isEmpty,
              gitPipeline.automaticSelectionCandidateRecords.isEmpty
        else { return false }
        let workKey = ManifestWriterWorkKey(
            scope: scope,
            sessionID: session.id,
            pipelineSessionID: pipeline.id
        )
        guard let writer = manifestWriters[gitPipeline.namespace] else { return true }
        return writer.inFlightBatch?.workKey != workKey &&
            writer.deferredHeadBatch?.workKey != workKey &&
            !writer.queuedWork.contains(where: { $0.workKey == workKey }) &&
            !writer.deferredWork.contains(where: { $0.workKey == workKey })
    }

    @discardableResult
    func liftManifestAuthorityIfVirgin(
        scope: PipelineScope,
        observedAuthority: CodeMapRootManifestAuthority,
        session: inout Session,
        pipeline: inout PipelineSession
    ) -> Bool {
        guard let currentAuthority = pipeline.git?.authority,
              observedAuthority != currentAuthority,
              observedAuthority.authorityGeneration >= currentAuthority.authorityGeneration,
              observedAuthority.authorityGeneration < UInt64.max,
              manifestPipelineIsVirgin(scope: scope, session: session, pipeline: pipeline)
        else { return false }
        guard let lifted = try? CodeMapRootManifestAuthority(
            authorityGeneration: observedAuthority.authorityGeneration + 1,
            repositoryBindingEpoch: currentAuthority.repositoryBindingEpoch,
            worktreeBindingEpoch: currentAuthority.worktreeBindingEpoch,
            layoutGeneration: currentAuthority.layoutGeneration,
            indexGeneration: currentAuthority.indexGeneration,
            checkoutConfigurationGeneration: currentAuthority.checkoutConfigurationGeneration,
            attributeGeneration: currentAuthority.attributeGeneration,
            sparseGeneration: currentAuthority.sparseGeneration,
            metadataGeneration: currentAuthority.metadataGeneration
        )
        else { return false }
        pipeline.git?.authority = lifted
        pipeline.git?.previouslyObservedManifestAuthority = observedAuthority
        return true
    }

    func completeManifestAdoption(
        scope: PipelineScope,
        operationID: UUID,
        outcome: ManifestAdoptionOutcome
    ) {
        drainingManifestAdoptionTasks.removeValue(forKey: operationID)
        guard let operation = manifestAdoptionOperations[scope],
              operation.attempt.operationID == operationID
        else { return }
        manifestAdoptionOperations.removeValue(forKey: scope)
        let attempt = operation.attempt
        if case var .eligible(current)? = roots[scope.rootEpoch],
           current.id == attempt.sessionID,
           current.generation == attempt.sessionGeneration,
           current.invalidationGeneration == attempt.invalidationGeneration,
           var currentPipeline = current.pipelines[scope.pipelineIdentity],
           currentPipeline.id == attempt.pipelineSessionID,
           currentPipeline.git?.manifestRevision == attempt.manifestRevision
        {
            switch outcome {
            case let .terminal(_, observedStaleAuthority):
                if let observedStaleAuthority {
                    _ = liftManifestAuthorityIfVirgin(
                        scope: scope,
                        observedAuthority: observedStaleAuthority,
                        session: &current,
                        pipeline: &currentPipeline
                    )
                }
                currentPipeline.git?.manifestLoadFinished = true
            case .retryable:
                currentPipeline.git?.manifestLoadStarted = false
                currentPipeline.git?.manifestLoadFinished = false
                currentPipeline.git?.manifestState = .dirtyRetryRequired
            case .superseded:
                break
            }
            current.pipelines[scope.pipelineIdentity] = currentPipeline
            roots[scope.rootEpoch] = .eligible(current)
        }
        for waiter in operation.waiters.values {
            waiter.resume()
        }
    }

    func manifestClassificationMatches(
        _ classification: GitBlobIdentityClassification,
        record: CodeMapRootManifestRecord,
        candidate: WorkspaceCodemapManifestBindingCandidate,
        session: Session
    ) -> Bool {
        guard classification.relativePath == candidate.identity.standardizedRelativePath,
              classification.repositoryRelativePath == record.repositoryRelativePath,
              classification.objectFormat == session.capability.gitCapability?.objectFormat,
              classification.porcelainRecord == nil,
              !classification.intentToAdd,
              !classification.hasConflictStages,
              !classification.skipWorktree,
              !classification.assumeUnchanged,
              classification.checkoutMaterialization == .bytePreserving,
              gitMode(classification) == record.gitMode,
              case let .oidEligible(currentOID) = classification.outcome,
              currentOID == record.locatorIdentity.blobOID
        else { return false }
        return true
    }

    func manifestBindingCandidateMatches(
        _ lhs: WorkspaceCodemapManifestBindingCandidate,
        _ rhs: WorkspaceCodemapManifestBindingCandidate
    ) -> Bool {
        lhs.identity == rhs.identity &&
            lhs.requestGeneration == rhs.requestGeneration &&
            lhs.pathGeneration == rhs.pathGeneration &&
            lhs.ingressGeneration == rhs.ingressGeneration
    }

    func manifestAdoptionIsCurrent(
        _ context: ManifestAdoptionContext,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> Bool {
        guard adoptionContextIsCurrent(context, rootEpoch: rootEpoch) else { return false }
        guard await overlay.isManifestAdoptionTicketCurrent(context.ticket) else { return false }
        return adoptionContextIsCurrent(context, rootEpoch: rootEpoch)
    }

    func adoptionContextIsCurrent(
        _ context: ManifestAdoptionContext,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        let scope = PipelineScope(
            rootEpoch: rootEpoch,
            pipelineIdentity: context.pipelineIdentity
        )
        guard manifestAdoptionOperations[scope]?.attempt.operationID == context.operationID,
              case let .eligible(session)? = roots[rootEpoch],
              let pipeline = session.pipelines[context.pipelineIdentity]
        else { return false }
        return session.id == context.sessionID &&
            session.generation == context.sessionGeneration &&
            session.invalidationGeneration == context.invalidationGeneration &&
            pipeline.id == context.pipelineSessionID &&
            session.registration.catalogGeneration == context.catalogGeneration &&
            session.capability.gitCapability?.repositoryAuthority == context.repositoryAuthority &&
            pipeline.git?.namespace == context.namespace &&
            pipeline.git?.authority == context.authority &&
            pipeline.git?.manifestRevision == context.manifestRevision
    }

    func updateManifestState(
        _ state: WorkspaceCodemapBindingManifestState,
        context: ManifestAdoptionContext,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard adoptionContextIsCurrent(context, rootEpoch: rootEpoch),
              case var .eligible(session)? = roots[rootEpoch],
              var pipeline = session.pipelines[context.pipelineIdentity]
        else { return }
        pipeline.git?.manifestState = state
        session.pipelines[context.pipelineIdentity] = pipeline
        roots[rootEpoch] = .eligible(session)
    }

    func updatePreviouslyObservedManifestAuthority(
        _ authority: CodeMapRootManifestAuthority?,
        context: ManifestAdoptionContext,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard adoptionContextIsCurrent(context, rootEpoch: rootEpoch),
              case var .eligible(session)? = roots[rootEpoch],
              var pipeline = session.pipelines[context.pipelineIdentity]
        else { return }
        pipeline.git?.previouslyObservedManifestAuthority = authority
        session.pipelines[context.pipelineIdentity] = pipeline
        roots[rootEpoch] = .eligible(session)
    }

    func reserveAdoptionRecords(
        _ count: Int,
        scope: PipelineScope
    ) -> UUID? {
        let currentRootRecordCount: Int
        let replacedRecordCount: Int
        if case let .eligible(session)? = roots[scope.rootEpoch] {
            currentRootRecordCount = session.pipelines.values.reduce(0) {
                addingSaturating($0, $1.git?.manifestRecords.count ?? 0)
            }
            replacedRecordCount = session.pipelines[scope.pipelineIdentity]?
                .git?.manifestRecords.count ?? 0
        } else {
            currentRootRecordCount = 0
            replacedRecordCount = 0
        }
        let pendingRootCount = adoptionReservations.reduce(0) { partial, item in
            guard item.key.rootEpoch == scope.rootEpoch, item.key != scope else { return partial }
            return addingSaturating(partial, item.value.recordCount)
        }
        let pendingCount = adoptionReservations.values.reduce(0) {
            addingSaturating($0, $1.recordCount)
        }
        guard let projectedRootCount = addingChecked(
            max(0, currentRootRecordCount - replacedRecordCount),
            addingSaturating(pendingRootCount, count)
        ),
            projectedRootCount <= policy.maximumRetainedManifestRecordCountPerRoot,
            adoptionReservations[scope] == nil,
            let reservedCount = addingChecked(
                max(0, retainedManifestRecordCount(excluding: nil) - replacedRecordCount),
                pendingCount
            ),
            let projectedCount = addingChecked(reservedCount, count),
            projectedCount <= policy.maximumRetainedManifestRecordCount
        else { return nil }
        let adoptionID = UUID()
        adoptionReservations[scope] = AdoptionReservation(
            id: adoptionID,
            recordCount: count,
            leaseBytesByRelativePath: [:]
        )
        return adoptionID
    }

    func finalizeAdoptionRecordReservation(
        _ count: Int,
        scope: PipelineScope,
        adoptionID: UUID
    ) -> Bool {
        guard var reservation = adoptionReservations[scope],
              reservation.id == adoptionID,
              count <= reservation.recordCount,
              count <= policy.maximumRetainedManifestRecordCountPerRoot
        else { return false }
        reservation.recordCount = count
        adoptionReservations[scope] = reservation
        return true
    }

    func reserveAdoptionLease(
        relativePath: String,
        bytes: UInt64,
        scope: PipelineScope,
        adoptionID: UUID
    ) -> Bool {
        guard var reservation = adoptionReservations[scope],
              reservation.id == adoptionID,
              reservation.leaseBytesByRelativePath[relativePath] == nil,
              let usage = adoptionLeaseUsage(),
              let rootUsage = adoptionLeaseUsage(rootEpoch: scope.rootEpoch),
              let projectedRootCount = addingChecked(rootUsage.count, 1),
              let projectedGlobalCount = addingChecked(usage.count, 1),
              let projectedRootBytes = addingChecked(rootUsage.bytes, bytes),
              let projectedGlobalBytes = addingChecked(usage.bytes, bytes),
              projectedRootCount <= policy.maximumManifestAdoptionLeaseCountPerRoot,
              projectedGlobalCount <= policy.maximumManifestAdoptionLeaseCount,
              projectedRootBytes <= policy.maximumManifestAdoptionLeaseByteCountPerRoot,
              projectedGlobalBytes <= policy.maximumManifestAdoptionLeaseByteCount
        else { return false }
        reservation.leaseBytesByRelativePath[relativePath] = bytes
        adoptionReservations[scope] = reservation
        return true
    }

    func releaseAdoptionLeaseReservation(
        relativePath: String,
        scope: PipelineScope,
        adoptionID: UUID
    ) {
        guard var reservation = adoptionReservations[scope],
              reservation.id == adoptionID
        else { return }
        reservation.leaseBytesByRelativePath.removeValue(forKey: relativePath)
        adoptionReservations[scope] = reservation
    }

    func adoptionLeaseUsage() -> (count: Int, bytes: UInt64)? {
        let reservations = Array(adoptionReservations.values) + Array(retainedAdoptions.values)
        var count = 0
        var bytes: UInt64 = 0
        for reservation in reservations {
            guard let nextCount = addingChecked(count, reservation.leaseCount),
                  let nextBytes = addingChecked(bytes, reservation.leaseBytes)
            else { return nil }
            count = nextCount
            bytes = nextBytes
        }
        return (count, bytes)
    }

    func adoptionLeaseUsage(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> (count: Int, bytes: UInt64)? {
        let reservations = adoptionReservations.filter { $0.key.rootEpoch == rootEpoch }.map(\.value) +
            retainedAdoptions.filter { $0.key.rootEpoch == rootEpoch }.map(\.value)
        var count = 0
        var bytes: UInt64 = 0
        for reservation in reservations {
            guard let nextCount = addingChecked(count, reservation.leaseCount),
                  let nextBytes = addingChecked(bytes, reservation.leaseBytes)
            else { return nil }
            count = nextCount
            bytes = nextBytes
        }
        return (count, bytes)
    }

    func releaseAdoptionReservation(
        scope: PipelineScope,
        adoptionID: UUID
    ) {
        guard adoptionReservations[scope]?.id == adoptionID else { return }
        adoptionReservations.removeValue(forKey: scope)
        pruneAdmissionHistory()
    }

    func releaseRetainedAdoptionPaths(
        _ relativePaths: Set<String>,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        for scope in retainedAdoptions.keys where scope.rootEpoch == rootEpoch {
            guard var retained = retainedAdoptions[scope] else { continue }
            var removedRecordCount = 0
            for relativePath in relativePaths {
                if retained.leaseBytesByRelativePath.removeValue(forKey: relativePath) != nil {
                    removedRecordCount += 1
                }
            }
            retained.recordCount = max(0, retained.recordCount - removedRecordCount)
            if retained.leaseBytesByRelativePath.isEmpty, retained.recordCount == 0 {
                retainedAdoptions.removeValue(forKey: scope)
            } else {
                retainedAdoptions[scope] = retained
            }
        }
    }

    func closePreparedManifestAdoptions(
        _ prepared: [PreparedManifestAdoption]
    ) async {
        for item in prepared {
            await item.lease?.close()
        }
    }

    func closeAdoptionEntries(
        _ entries: [WorkspaceCodemapLiveManifestAdoptionEntry]
    ) async {
        for entry in entries {
            await entry.lease.close()
        }
    }

    func retainedManifestRecordCount(excluding rootEpoch: WorkspaceCodemapRootEpoch?) -> Int {
        roots.reduce(0) { partial, item in
            if item.key == rootEpoch {
                return partial
            }
            guard case let .eligible(session) = item.value else { return partial }
            return session.pipelines.values.reduce(partial) {
                addingSaturating($0, $1.git?.manifestRecords.count ?? 0)
            }
        }
    }

    func admitOrQueue(
        requestID: UUID,
        demand: WorkspaceCodemapBindingDemand,
        cancellation: DemandCancellationState,
        continuation: CheckedContinuation<WorkspaceCodemapBindingDemandResult, Never>
    ) {
        guard !cancellation.isCancelled else {
            continuation.resume(returning: .cancelled)
            return
        }
        switch validateDemand(demand) {
        case let .result(result):
            continuation.resume(returning: result)
        case let .valid(context):
            if canAdmit(demand, rootEpoch: context.rootEpoch) {
                startRequest(
                    requestID: requestID,
                    demand: demand,
                    context: context,
                    continuation: continuation
                )
            } else if canQueue(demand, rootEpoch: context.rootEpoch) {
                ensureQueueOrdinalCapacity()
                guard let next = addingChecked(nextQueueOrdinal, 1) else {
                    recordBusy(context.rootEpoch)
                    continuation.resume(returning: .busy(retryAfterMilliseconds: nil))
                    return
                }
                let ordinal = nextQueueOrdinal
                nextQueueOrdinal = next
                queuedRequests[requestID] = QueuedRequest(
                    id: requestID,
                    rootEpoch: context.rootEpoch,
                    demand: demand,
                    enqueueOrdinal: ordinal,
                    continuation: continuation
                )
                queueOrder.append(requestID)
            } else {
                recordBusy(context.rootEpoch)
                continuation.resume(returning: .busy(retryAfterMilliseconds: nil))
            }
        }
    }

    func validateDemand(_ demand: WorkspaceCodemapBindingDemand) -> DemandValidation {
        let rootEpoch = WorkspaceCodemapRootEpoch(
            rootID: demand.identity.rootID,
            rootLifetimeID: demand.identity.rootLifetimeID
        )
        guard let root = roots[rootEpoch] else { return .result(.rejected(.rootNotRegistered)) }
        guard case let .eligible(session) = root else {
            return .result(.rejected(.capabilityUnavailable))
        }
        guard demand.identity.rootID == session.capability.rootEpoch.rootID,
              demand.identity.rootLifetimeID == session.capability.rootEpoch.rootLifetimeID
        else { return .result(.rejected(.rootEpochMismatch)) }
        guard WorkspaceCodemapRootPathBinding.matches(
            demand.identity.standardizedRootPath,
            authorizedRootURL: session.registration.capabilityRequest.loadedRootURL
        )
        else { return .result(.rejected(.rootPathMismatch)) }
        guard WorkspaceCodemapArtifactBindingIdentity(
            rootID: demand.identity.rootID,
            rootLifetimeID: demand.identity.rootLifetimeID,
            fileID: demand.identity.fileID,
            standardizedRootPath: demand.identity.standardizedRootPath,
            standardizedRelativePath: demand.identity.standardizedRelativePath,
            standardizedFullPath: demand.identity.standardizedFullPath
        ) == demand.identity
        else { return .result(.rejected(.invalidIdentity)) }
        guard demand.catalogGeneration == session.registration.catalogGeneration else {
            return .result(.rejected(.catalogGenerationMismatch))
        }
        guard demand.requestGeneration > 0 else {
            return .result(.rejected(.requestGenerationInvalid))
        }
        let fileExtension = (demand.identity.standardizedRelativePath as NSString).pathExtension
        guard SyntaxManager.shared.language(forFileExtension: fileExtension) == demand.language else {
            return .result(.unavailable(.unsupportedFileType))
        }
        let pipelineIdentity: CodeMapPipelineIdentity
        do {
            pipelineIdentity = try ensurePipeline(
                rootEpoch: rootEpoch,
                language: demand.language
            )
        } catch {
            return .result(.unavailable(.unsupportedFileType))
        }
        guard case let .eligible(updatedSession)? = roots[rootEpoch] else {
            return .result(.rejected(.staleCompletion))
        }
        let currentPathGeneration = session.pathGenerations[demand.identity.standardizedRelativePath]
            ?? demand.pathGeneration
        guard currentPathGeneration == demand.pathGeneration else {
            return .result(.rejected(.stalePathGeneration))
        }
        guard demand.ingressGeneration == session.registration.ingressGeneration else {
            return .result(.rejected(.staleIngressGeneration))
        }
        return .valid(ValidatedDemandContext(
            rootEpoch: rootEpoch,
            session: updatedSession,
            pipelineIdentity: pipelineIdentity,
            pathGeneration: currentPathGeneration
        ))
    }

    func publishedArtifactLookupContext(
        _ request: WorkspaceCodemapPublishedArtifactLookupRequest
    ) -> Result<PublishedArtifactLookupContext, WorkspaceCodemapPublishedArtifactLookupMissReason> {
        let rootEpoch = WorkspaceCodemapRootEpoch(
            rootID: request.identity.rootID,
            rootLifetimeID: request.identity.rootLifetimeID
        )
        guard case let .eligible(session)? = roots[rootEpoch] else {
            return .failure(.rootUnavailable)
        }
        guard WorkspaceCodemapRootPathBinding.matches(
            request.identity.standardizedRootPath,
            authorizedRootURL: session.registration.capabilityRequest.loadedRootURL
        ),
            request.catalogGeneration == session.registration.catalogGeneration,
            request.ingressGeneration == session.registration.ingressGeneration,
            request.requestGeneration == request.pathGeneration,
            request.requestGeneration > 0
        else {
            return .failure(.currentnessMismatch)
        }
        let fileExtension = (request.identity.standardizedRelativePath as NSString).pathExtension
        guard SyntaxManager.shared.language(forFileExtension: fileExtension) == request.language,
              let pipelineIdentity = try? SyntaxManager.shared.pipelineIdentity(
                  for: request.language,
                  decoderPolicy: .workspaceAutomaticV1
              ),
              let pipeline = session.pipelines[pipelineIdentity]
        else {
            return .failure(.unsupportedFileType)
        }
        let pathGeneration = session.pathGenerations[request.identity.standardizedRelativePath]
            ?? request.pathGeneration
        guard pathGeneration == request.pathGeneration,
              let gitCapability = session.capability.gitCapability,
              let repositoryRelativePath = repositoryPath(
                  loadedRootRelativePath: request.identity.standardizedRelativePath,
                  prefix: gitCapability.repositoryRelativeLoadedRootPrefix
              ),
              let record = pipeline.git?.manifestRecords[repositoryRelativePath]
        else {
            return .failure(.graphIndexMissing)
        }
        guard record.bindingGeneration == request.pathGeneration,
              record.locatorIdentity.repositoryNamespace == gitCapability.repositoryNamespace,
              record.locatorIdentity.pipelineIdentity == pipelineIdentity,
              record.locatorIdentity.blobOID.objectFormat == gitCapability.objectFormat
        else {
            return .failure(.currentnessMismatch)
        }
        return .success(PublishedArtifactLookupContext(
            rootEpoch: rootEpoch,
            sessionID: session.id,
            sessionGeneration: session.generation,
            invalidationGeneration: session.invalidationGeneration,
            pipelineSessionID: pipeline.id,
            pipelineIdentity: pipelineIdentity,
            repositoryRelativePath: repositoryRelativePath,
            pathGeneration: pathGeneration,
            record: record
        ))
    }

    func publishedArtifactLookupIsCurrent(
        _ context: PublishedArtifactLookupContext,
        request: WorkspaceCodemapPublishedArtifactLookupRequest
    ) -> Bool {
        guard case let .eligible(session)? = roots[context.rootEpoch],
              session.id == context.sessionID,
              session.generation == context.sessionGeneration,
              session.invalidationGeneration == context.invalidationGeneration,
              session.registration.catalogGeneration == request.catalogGeneration,
              session.registration.ingressGeneration == request.ingressGeneration,
              let pipeline = session.pipelines[context.pipelineIdentity],
              pipeline.id == context.pipelineSessionID,
              pipeline.git?.manifestRecords[context.repositoryRelativePath] == context.record
        else { return false }
        let pathGeneration = session.pathGenerations[request.identity.standardizedRelativePath]
            ?? request.pathGeneration
        return pathGeneration == context.pathGeneration &&
            pathGeneration == request.pathGeneration
    }

    func publishedArtifactOutcomeMatches(
        _ outcome: CodeMapSyntaxArtifactOutcome,
        manifestOutcome: CodeMapRootManifestOutcome
    ) -> Bool {
        switch (outcome, manifestOutcome) {
        case (.ready, .ready),
             (.readyNoSymbols, .readyNoSymbols),
             (.oversize, .terminalOversize),
             (.decodeFailed, .terminalDecodeFailure),
             (.parseFailed, .terminalParseFailure):
            true
        default:
            false
        }
    }

    func recordPublishedArtifactLookupMiss(
        request: WorkspaceCodemapPublishedArtifactLookupRequest,
        reason: WorkspaceCodemapPublishedArtifactLookupMissReason
    ) {
        incrementCounter(\.publishedArtifactLookupMisses)
        emit(
            .publishedArtifactLookupMiss,
            rootEpoch: WorkspaceCodemapRootEpoch(
                rootID: request.identity.rootID,
                rootLifetimeID: request.identity.rootLifetimeID
            ),
            publishedArtifactLookupMissReason: reason
        )
    }

    /// Source and manifest mode of one registered root, derived from real session state.
    func sourceMode(rootEpoch: WorkspaceCodemapRootEpoch) -> WorkspaceCodemapRootSourceMode? {
        guard case let .eligible(session)? = roots[rootEpoch] else { return nil }
        return WorkspaceCodemapRootSourceMode(
            sourceKind: session.capability.gitCapability == nil ? .filesystem : .git,
            manifestMode: session.manifest.writerSession == nil ? .notApplicable : .git
        )
    }

    // The single classification dispatch used by both the graph batch path and interactive demand.
    //
    // Git keeps its existing discovery-based classifier. A filesystem root classifies with no Git
    // process at all, and an unavailable proof surfaces as a typed transient batch failure rather
    // than an empty success.
}
