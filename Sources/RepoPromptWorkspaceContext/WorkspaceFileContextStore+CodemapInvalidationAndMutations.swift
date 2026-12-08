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

extension WorkspaceFileContextStore {
    func standardizedCodemapInvalidationCommand(
        _ command: CodemapInvalidationCommand
    ) -> CodemapInvalidationCommand? {
        switch command {
        case let .modified(paths):
            let safe = Set(paths.map(StandardizedPath.relative).filter { !$0.isEmpty })
            return safe.isEmpty ? nil : .modified(safe)
        case let .deleted(paths):
            let safe = Set(paths.map(StandardizedPath.relative).filter { !$0.isEmpty })
            return safe.isEmpty ? nil : .deleted(safe)
        case let .securityExcluded(paths):
            let safe = Set(paths.map(StandardizedPath.relative).filter { !$0.isEmpty })
            return safe.isEmpty ? nil : .securityExcluded(safe)
        case let .renamed(from, to):
            let oldPath = StandardizedPath.relative(from)
            let newPath = StandardizedPath.relative(to)
            guard !oldPath.isEmpty, !newPath.isEmpty else { return nil }
            return .renamed(from: oldPath, to: newPath)
        case .watcherGap, .checkout, .repositoryAuthority, .catalogAdvanced, .unload:
            return command
        }
    }

    func codemapPaths(
        in commands: [CodemapInvalidationCommand]
    ) -> Set<String> {
        var paths = Set<String>()
        for command in commands {
            switch command {
            case let .modified(commandPaths), let .deleted(commandPaths),
                 let .securityExcluded(commandPaths):
                paths.formUnion(commandPaths)
            case let .renamed(from, to):
                paths.insert(from)
                paths.insert(to)
            case .watcherGap, .checkout, .repositoryAuthority, .catalogAdvanced, .unload:
                break
            }
        }
        return paths
    }

    func fenceCodemapPaths(
        rootID: UUID,
        commands rawCommands: [CodemapInvalidationCommand],
        cancelWaitWithCaller: Bool = false
    ) async -> CodemapPathFenceToken? {
        let launch = beginCodemapPathInvalidation(rootID: rootID, commands: rawCommands)
        if cancelWaitWithCaller {
            if let flightID = launch.flightID {
                do {
                    try await waitForCodemapPathInvalidationFlight(flightID: flightID)
                } catch {
                    releaseCodemapPathFence(launch.token, didCommitMutation: false)
                    return nil
                }
            }
            if Task.isCancelled {
                releaseCodemapPathFence(launch.token, didCommitMutation: false)
                return nil
            }
            return launch.token
        }
        await launch.task?.value
        return launch.token
    }

    func waitForCodemapPathInvalidationFlight(flightID: UUID) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard activeCodemapPathInvalidationFlightIDs.contains(flightID) else {
                    continuation.resume()
                    return
                }
                codemapPathInvalidationWaitersByFlightID[flightID, default: [:]][waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelCodemapPathInvalidationWaiter(flightID: flightID, waiterID: waiterID) }
        }
        try Task.checkCancellation()
    }

    func cancelCodemapPathInvalidationWaiter(flightID: UUID, waiterID: UUID) {
        guard let continuation = codemapPathInvalidationWaitersByFlightID[flightID]?
            .removeValue(forKey: waiterID)
        else { return }
        if codemapPathInvalidationWaitersByFlightID[flightID]?.isEmpty == true {
            codemapPathInvalidationWaitersByFlightID.removeValue(forKey: flightID)
        }
        continuation.resume(throwing: CancellationError())
    }

    func resumeCodemapPathInvalidationWaiters(flightID: UUID) {
        activeCodemapPathInvalidationFlightIDs.remove(flightID)
        let waiters = codemapPathInvalidationWaitersByFlightID.removeValue(forKey: flightID) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    /// Revokes path-level authority immediately for an explicit file mutation without making
    /// disk I/O wait behind retained publisher-derived codemap convergence. The returned token
    /// and retained flight continue fencing demand/projection admission until derived work settles.
    func beginCodemapPathFence(
        rootID: UUID,
        commands: [CodemapInvalidationCommand]
    ) -> CodemapPathFenceToken? {
        beginCodemapPathInvalidation(rootID: rootID, commands: commands).token
    }

    /// Invalidates codemap graph-index authority synchronously, while letting publisher ingress
    /// commit the basic catalog without awaiting derived engine/graph convergence.
    func beginCodemapPathInvalidation(
        rootID: UUID,
        commands rawCommands: [CodemapInvalidationCommand],
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        diagnosticRootToken: UUID? = nil,
        servicePublicationSequence: UInt64? = nil
    ) -> (token: CodemapPathFenceToken?, flightID: UUID?, task: Task<Void, Never>?) {
        let commands = rawCommands.compactMap(standardizedCodemapInvalidationCommand)
        let paths = codemapPaths(in: commands)
        guard !paths.isEmpty, let state = rootStatesByID[rootID] else { return (nil, nil, nil) }
        let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)

        retainCodemapRootStatusCoverageAcrossPathInvalidation(
            rootEpoch: rootEpoch,
            standardizedRelativePaths: paths
        )
        advanceCodemapGraphIndexInvalidationGeneration(rootEpoch: rootEpoch)
        _ = cancelCodemapGraphIndexBuildLaunchForInvalidation(rootEpoch: rootEpoch)

        let token = CodemapPathFenceToken(
            id: UUID(),
            rootEpoch: rootEpoch,
            standardizedRelativePaths: paths,
            shouldRescheduleGraphIndex: true
        )
        codemapPathFenceTokensByID[token.id] = token

        let predecessorTask = codemapPathInvalidationFlightsByRootEpoch[rootEpoch]?.task
        let cleanupTask = codemapCleanupFlightsByRootID[rootID]?.task
        guard var session = codemapSessionsByRootEpoch[rootEpoch] else {
            #if DEBUG
                guard codemapPathInvalidationStageHandlerForTesting != nil else {
                    return (token, nil, nil)
                }
                let flightID = UUID()
                activeCodemapPathInvalidationFlightIDs.insert(flightID)
                let task = Task { [weak self] in
                    guard let self else { return }
                    await reportCodemapPathInvalidationStage(
                        .rootMutationFence,
                        rootEpoch: rootEpoch,
                        flightID: flightID,
                        publicationCorrelation: publicationCorrelation,
                        diagnosticRootToken: diagnosticRootToken,
                        servicePublicationSequence: servicePublicationSequence
                    )
                    await finishCodemapPathInvalidationWithoutAuthority(
                        flightID: flightID,
                        rootEpoch: rootEpoch
                    )
                }
                codemapPathInvalidationFlightsByRootEpoch[rootEpoch] = CodemapPathInvalidationFlight(
                    id: flightID,
                    rootEpoch: rootEpoch,
                    task: task
                )
                return (token, flightID, task)
            #else
                return (token, nil, nil)
            #endif
        }

        let removedMarkerReadiness = session.markerReadinessByFileID.values
            .filter { paths.contains($0.standardizedRelativePath) }
            .map {
                WorkspaceCodemapMarkerReadinessChange(
                    fileID: $0.fileID,
                    standardizedRelativePath: $0.standardizedRelativePath,
                    requestGeneration: $0.requestGeneration,
                    pathGeneration: $0.pathGeneration,
                    state: .unavailable
                )
            }
            .sorted {
                if $0.standardizedRelativePath != $1.standardizedRelativePath {
                    return $0.standardizedRelativePath < $1.standardizedRelativePath
                }
                return $0.fileID.uuidString < $1.fileID.uuidString
            }
        for change in removedMarkerReadiness {
            session.markerReadinessByFileID.removeValue(forKey: change.fileID)
        }
        let markerReadinessEvent: WorkspaceCodemapMarkerReadinessEvent? = if removedMarkerReadiness.isEmpty {
            nil
        } else {
            WorkspaceCodemapMarkerReadinessEvent(
                rootEpoch: rootEpoch,
                revision: session.markerReadinessRevision &+ 1,
                changes: removedMarkerReadiness
            )
        }
        if markerReadinessEvent != nil {
            session.markerReadinessRevision &+= 1
        }

        var affectedRecords: [CodemapDemandRecord] = []
        for (fileID, record) in session.demandsByFileID where paths.contains(record.identity.standardizedRelativePath) {
            affectedRecords.append(record)
            session.demandsByFileID.removeValue(forKey: fileID)
            session.bundlesByRequestID.removeValue(forKey: record.ticket.requestID)?.close()
        }
        let affectedRequestIDs = Set(affectedRecords.map(\.ticket.requestID))
        session.presentationRecordsByID = session.presentationRecordsByID.filter {
            $0.value.requestIDs.isDisjoint(with: affectedRequestIDs)
        }
        for record in affectedRecords {
            record.task?.cancel()
        }
        for path in paths {
            let current = session.pathGenerationsByRelativePath[path] ?? session.authority.ingressGeneration
            session.pathGenerationsByRelativePath[path] = current == .max ? .max : current + 1
        }

        let graph = session.selectionGraph
        codemapSessionsByRootEpoch[rootEpoch] = session
        if let markerReadinessEvent {
            yieldCodemapMarkerReadiness(markerReadinessEvent)
        }

        let flightID = UUID()
        activeCodemapPathInvalidationFlightIDs.insert(flightID)
        let task = Task { [weak self] in
            guard let self else { return }
            await reportCodemapPathInvalidationStage(
                .rootMutationFence,
                rootEpoch: rootEpoch,
                flightID: flightID,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                servicePublicationSequence: servicePublicationSequence
            )
            guard await waitForCodemapRootMutationFenceIfNeeded(rootEpoch: rootEpoch) else {
                await finishCodemapPathInvalidation(flightID: flightID, authority: session.authority)
                return
            }
            if let cleanupTask {
                await reportCodemapPathInvalidationStage(
                    .cleanupFlight,
                    rootEpoch: rootEpoch,
                    flightID: flightID,
                    publicationCorrelation: publicationCorrelation,
                    diagnosticRootToken: diagnosticRootToken,
                    servicePublicationSequence: servicePublicationSequence
                )
                await cleanupTask.value
            }
            if let predecessorTask {
                await reportCodemapPathInvalidationStage(
                    .predecessorFlight,
                    rootEpoch: rootEpoch,
                    flightID: flightID,
                    publicationCorrelation: publicationCorrelation,
                    diagnosticRootToken: diagnosticRootToken,
                    servicePublicationSequence: servicePublicationSequence
                )
                await predecessorTask.value
            }
            guard await codemapAuthorityIsCurrent(session.authority) else {
                await finishCodemapPathInvalidation(flightID: flightID, authority: session.authority)
                return
            }
            await performCodemapPathInvalidation(
                flightID: flightID,
                authority: session.authority,
                engine: session.engine,
                setupTask: session.setupTask,
                graph: graph,
                commands: commands,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                servicePublicationSequence: servicePublicationSequence
            )
        }
        codemapPathInvalidationFlightsByRootEpoch[rootEpoch] = CodemapPathInvalidationFlight(
            id: flightID,
            rootEpoch: rootEpoch,
            task: task
        )
        return (token, flightID, task)
    }

    func retainCodemapRootStatusCoverageAcrossPathInvalidation(
        rootEpoch: WorkspaceCodemapRootEpoch,
        standardizedRelativePaths: Set<String>
    ) {
        guard var baseline = codemapRootStatusCoverageBaselinesByRootEpoch[rootEpoch],
              let state = rootStatesByID[rootEpoch.rootID],
              state.lifetimeID == rootEpoch.rootLifetimeID,
              let authority = currentCodemapAuthority(rootEpoch: rootEpoch),
              let shard = codemapGraphIndexCatalogShardAndToken(authority: authority)?.shard
        else { return }

        for path in standardizedRelativePaths {
            guard let fileID = state.fileIDsByRelativePath[path],
                  shard.projectionFileIndexByID[fileID] != nil,
                  baseline.invalidatedCandidateFileIDs.insert(fileID).inserted
            else { continue }
            baseline.retainedCandidateCount = baseline.retainedCandidateCount > 0
                ? baseline.retainedCandidateCount - 1
                : 0
        }
        codemapRootStatusCoverageBaselinesByRootEpoch[rootEpoch] = baseline
    }

    func performCodemapPathInvalidation(
        flightID: UUID,
        authority: CodemapRootAuthority,
        engine: WorkspaceCodemapBindingEngine?,
        setupTask: Task<CodemapSetupDisposition, Never>?,
        graph: WorkspaceCodemapSelectionGraph?,
        commands: [CodemapInvalidationCommand],
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation?,
        diagnosticRootToken: UUID?,
        servicePublicationSequence: UInt64?
    ) async {
        func report(_ stage: CodemapPathInvalidationStage) async {
            await reportCodemapPathInvalidationStage(
                stage,
                rootEpoch: authority.rootEpoch,
                flightID: flightID,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                servicePublicationSequence: servicePublicationSequence
            )
        }

        let destructiveFence = destructiveCodemapGraphFence(
            rootID: authority.rootEpoch.rootID,
            commands: commands
        )
        if let setupTask {
            await report(.setup)
            _ = await setupTask.value
        }
        let resolvedEngine = engine ?? codemapSessionsByRootEpoch[authority.rootEpoch]?.engine
        if let resolvedEngine {
            // Destructive ordering is deliberate: remove the overlay contribution first, then
            // install the cumulative graph fence, and only then publish consumer completion.
            await report(.engineInvalidation)
            await applyCodemapInvalidationCommands(
                commands,
                rootEpoch: authority.rootEpoch,
                engine: resolvedEngine
            )
        }
        if let graph, let destructiveFence, !destructiveFence.fileIDs.isEmpty {
            await report(.graphContributionFence)
            _ = await graph.fenceFiles(
                fileIDs: destructiveFence.fileIDs,
                reason: destructiveFence.reason
            )
        }
        await report(.completionPublication)
        await finishCodemapPathInvalidation(
            flightID: flightID,
            authority: authority
        )
    }

    func destructiveCodemapGraphFence(
        rootID: UUID,
        commands: [CodemapInvalidationCommand]
    ) -> (fileIDs: Set<UUID>, reason: WorkspaceCodemapGraphFenceReason)? {
        guard let fileIDsByRelativePath = rootStatesByID[rootID]?.fileIDsByRelativePath else { return nil }
        var fileIDs = Set<UUID>()
        var reason: WorkspaceCodemapGraphFenceReason = .deleted
        for command in commands {
            switch command {
            case let .deleted(paths):
                fileIDs.formUnion(paths.compactMap { fileIDsByRelativePath[$0] })
            case let .renamed(from, to):
                reason = .renamed
                if let fileID = fileIDsByRelativePath[from] { fileIDs.insert(fileID) }
                if let fileID = fileIDsByRelativePath[to] { fileIDs.insert(fileID) }
            case let .securityExcluded(paths):
                reason = .securityExcluded
                fileIDs.formUnion(paths.compactMap { fileIDsByRelativePath[$0] })
            case .modified, .watcherGap, .checkout, .repositoryAuthority, .catalogAdvanced, .unload:
                break
            }
        }
        return fileIDs.isEmpty ? nil : (fileIDs, reason)
    }

    func reportCodemapPathInvalidationStage(
        _ stage: CodemapPathInvalidationStage,
        rootEpoch: WorkspaceCodemapRootEpoch,
        flightID: UUID,
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation?,
        diagnosticRootToken: UUID?,
        servicePublicationSequence: UInt64?
    ) async {
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceIngress.codemapInvalidationStage,
            correlation: publicationCorrelation,
            EditFlowPerf.Dimensions(
                outcome: stage.rawValue,
                rootToken: diagnosticRootToken?.uuidString,
                barrierSequence: servicePublicationSequence,
                observerToken: flightID.uuidString
            )
        )
        #if DEBUG
            await codemapPathInvalidationStageHandlerForTesting?(rootEpoch, flightID, stage)
        #endif
    }

    @discardableResult
    func removeCodemapPathInvalidationFlight(
        rootEpoch: WorkspaceCodemapRootEpoch,
        flightID: UUID
    ) -> Bool {
        guard codemapPathInvalidationFlightsByRootEpoch[rootEpoch]?.id == flightID else { return false }
        codemapPathInvalidationFlightsByRootEpoch.removeValue(forKey: rootEpoch)
        return true
    }

    @discardableResult
    func removeCodemapPathFenceToken(id: UUID) -> Bool {
        codemapPathFenceTokensByID.removeValue(forKey: id) != nil
    }

    func finishCodemapPathInvalidationWithoutAuthority(
        flightID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        let removedActiveFlight = removeCodemapPathInvalidationFlight(
            rootEpoch: rootEpoch,
            flightID: flightID
        )
        resumeCodemapPathInvalidationWaiters(flightID: flightID)
        guard removedActiveFlight else { return }
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: rootEpoch)
        resumeCodemapPathQuiescenceWaitersIfNeeded(rootEpoch: rootEpoch)
    }

    func finishCodemapPathInvalidation(
        flightID: UUID,
        authority: CodemapRootAuthority
    ) async {
        let removedActiveFlight = removeCodemapPathInvalidationFlight(
            rootEpoch: authority.rootEpoch,
            flightID: flightID
        )
        resumeCodemapPathInvalidationWaiters(flightID: flightID)
        guard removedActiveFlight else { return }
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(
            rootEpoch: authority.rootEpoch
        )
        resumeCodemapPathQuiescenceWaitersIfNeeded(rootEpoch: authority.rootEpoch)
    }

    func releaseCodemapPathFence(
        _ token: CodemapPathFenceToken?,
        didCommitMutation: Bool = true
    ) {
        guard let token else { return }
        guard removeCodemapPathFenceToken(id: token.id) else {
            #if DEBUG
                discardedCodemapPathFenceReleaseCounterForTesting += 1
            #endif
            return
        }
        // The fence itself advanced projection/path authority and cancelled old work. A failed
        // disk mutation still needs one restoration preload, while committed work needs the same
        // reschedule against the new public catalog.
        if token.shouldRescheduleGraphIndex {
            codemapGraphIndexBuildReschedulePendingRootEpochs.insert(token.rootEpoch)
        }
        _ = didCommitMutation
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: token.rootEpoch)
        resumeCodemapPathQuiescenceWaitersIfNeeded(rootEpoch: token.rootEpoch)
    }

    func retainCodemapPathFenceUntilMutationDrain(
        _ token: CodemapPathFenceToken?,
        service: FileSystemService,
        relativePaths: Set<String>
    ) {
        Task { [weak self] in
            await service.awaitMutationDrain(conflictingWith: relativePaths)
            await self?.releaseCodemapPathFence(token, didCommitMutation: true)
        }
    }

    func cancelCodemapGraphIndexBuildLaunchForInvalidation(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Task<Void, Never>? {
        codemapGraphIndexRetryExhaustionByRootEpoch.removeValue(forKey: rootEpoch)
        codemapGraphIndexBuildRetriesByRootEpoch.removeValue(forKey: rootEpoch)?.task.cancel()
        guard let launch = codemapGraphIndexBuildLaunchesByRootEpoch.removeValue(
            forKey: rootEpoch
        ) else { return nil }
        launch.task?.cancel()
        recordCodemapGraphIndexBuildStoreEvent(
            .superseded,
            rootEpoch: rootEpoch,
            phase: .superseded
        )
        return launch.task
    }

    func detachCodemapSession(
        rootEpoch: WorkspaceCodemapRootEpoch,
        invalidationCommands: [CodemapInvalidationCommand] = [.catalogAdvanced],
        graphInvalidationReason: WorkspaceCodemapGraphRevocationReason =
            .rootAuthorityChanged
    ) -> CodemapCleanupFlight? {
        codemapGraphIndexRetryExhaustionByRootEpoch.removeValue(forKey: rootEpoch)
        let launch = codemapGraphIndexBuildLaunchesByRootEpoch.removeValue(forKey: rootEpoch)
        launch?.task?.cancel()
        if launch != nil {
            recordCodemapGraphIndexBuildStoreEvent(
                .cancelled,
                rootEpoch: rootEpoch,
                phase: .cancelled
            )
        }
        let eligibilityFlight = codemapEligibilityFlightsByRootEpoch.removeValue(forKey: rootEpoch)
        eligibilityFlight?.task.cancel()
        let graphIndexRetry = codemapGraphIndexBuildRetriesByRootEpoch.removeValue(forKey: rootEpoch)
        graphIndexRetry?.task.cancel()
        // A recovery flight from an earlier authority replacement belongs to the lifetime being
        // detached now, so it is cancelled here and drained with the other predecessor work below.
        let authorityRecoveryFlight = codemapRootAuthorityRecoveryFlightsByRootEpoch
            .removeValue(forKey: rootEpoch)
        authorityRecoveryFlight?.task.cancel()
        let completedEligibility = codemapCompletedEligibilityByRootEpoch.removeValue(
            forKey: rootEpoch
        )
        let session = codemapSessionsByRootEpoch.removeValue(forKey: rootEpoch)
        codemapGraphAccountingByRootEpoch.removeValue(forKey: rootEpoch)
        codemapGraphIndexExecutionStatesByRootEpoch.removeValue(forKey: rootEpoch)
        codemapRootStatusCoverageBaselinesByRootEpoch.removeValue(forKey: rootEpoch)
        publishCodemapRootStatusesIfChanged()
        if let session, !session.markerReadinessByFileID.isEmpty {
            let changes = session.markerReadinessByFileID.values.map {
                WorkspaceCodemapMarkerReadinessChange(
                    fileID: $0.fileID,
                    standardizedRelativePath: $0.standardizedRelativePath,
                    requestGeneration: $0.requestGeneration,
                    pathGeneration: $0.pathGeneration,
                    state: .unavailable
                )
            }.sorted {
                if $0.standardizedRelativePath != $1.standardizedRelativePath {
                    return $0.standardizedRelativePath < $1.standardizedRelativePath
                }
                return $0.fileID.uuidString < $1.fileID.uuidString
            }
            yieldCodemapMarkerReadiness(WorkspaceCodemapMarkerReadinessEvent(
                rootEpoch: rootEpoch,
                revision: session.markerReadinessRevision &+ 1,
                changes: changes
            ))
        }
        let unloadsRoot = invalidationCommands.contains(where: \.unloadsRoot)
        let retainedTerminalRelease = codemapRetainedTerminalReleasesByRootEpoch[rootEpoch]
        // A retained terminal release is the root's last record of an epoch whose engine handle an
        // earlier detach already took, so an unload has to be admitted on that alone. Only a
        // terminal command is admitted that way: a non-terminal invalidation for an epoch with no
        // live work would re-run an invalidation the engine has already applied.
        // An in-flight authority recovery is outstanding root work in its own right — during that
        // interval it is the only record of the revoked authority — so it must reach the cleanup
        // flight below rather than be cancelled and forgotten here.
        guard session != nil || launch != nil || eligibilityFlight != nil || completedEligibility != nil
            || graphIndexRetry != nil || authorityRecoveryFlight != nil
            || (unloadsRoot && retainedTerminalRelease != nil)
        else {
            return codemapCleanupFlightsByRootID[rootEpoch.rootID]
        }
        advanceCodemapGraphIndexInvalidationGeneration(rootEpoch: rootEpoch)
        guard let authority = session?.authority ?? launch?.authority ?? eligibilityFlight?.authority
            ?? completedEligibility?.authority ?? graphIndexRetry?.authority
            ?? authorityRecoveryFlight?.authority ?? retainedTerminalRelease?.authority
        else {
            return codemapCleanupFlightsByRootID[rootEpoch.rootID]
        }
        let detachedEngine = session?.engine ?? retainedTerminalRelease?.engine
        // The epoch's engine handle changes owner here. A terminal detach hands it to the cleanup
        // chain that releases it, so the retained record is retired; every other detach leaves the
        // epoch registered with the engine and no session holding it, so the record is what keeps
        // that obligation reachable until a later setup or unload takes it.
        if unloadsRoot {
            codemapRetainedTerminalReleasesByRootEpoch.removeValue(forKey: rootEpoch)
        } else if let detachedEngine {
            codemapRetainedTerminalReleasesByRootEpoch[rootEpoch] = CodemapRetainedTerminalRelease(
                authority: authority,
                engine: detachedEngine
            )
        }
        let authorityGeneration = codemapAuthorityGenerationsByRootEpoch[rootEpoch]
            ?? authority.ingressGeneration
        codemapAuthorityGenerationsByRootEpoch[rootEpoch] = authorityGeneration == .max
            ? 0
            : authorityGeneration + 1
        session?.setupTask?.cancel()
        session?.graphStatusTask?.cancel()
        session?.graphExecutionStatusTask?.cancel()
        let demandRecords = session.map { Array($0.demandsByFileID.values) } ?? []
        for record in demandRecords {
            record.task?.cancel()
        }
        for bundle in session.map({ Array($0.bundlesByRequestID.values) }) ?? [] {
            bundle.close()
        }
        let predecessorTasks = (codemapPathInvalidationFlightsByRootEpoch[rootEpoch].map { [$0.task] } ?? [])
            + (authorityRecoveryFlight.map { [$0.task] } ?? [])
        let detached = DetachedCodemapSession(
            authority: authority,
            registry: session?.runtime?.bindingIntegrationRegistry,
            routeToken: session?.routeToken,
            // Recovery-only and record-less detaches have no session left, but still have to
            // terminalize the engine epoch the revoked authority belonged to.
            engine: detachedEngine,
            owners: demandRecords.map(\.owner),
            setupTask: session?.setupTask,
            demandTasks: demandRecords.compactMap(\.task),
            graphStatusTask: session?.graphStatusTask,
            graphExecutionStatusTask: session?.graphExecutionStatusTask,
            selectionGraph: session?.selectionGraph,
            preloadLaunchTask: launch?.task,
            eligibilityTask: eligibilityFlight?.task,
            graphIndexRetryTask: graphIndexRetry?.task,
            predecessorTasks: predecessorTasks,
            invalidationCommands: invalidationCommands.compactMap(
                standardizedCodemapInvalidationCommand
            ),
            graphInvalidationReason: graphInvalidationReason
        )
        return startCodemapCleanup(detached)
    }

    /// Registers one detached session as the root's outstanding cleanup obligation.
    ///
    /// A root has at most one registered flight, and it is the tail of a strictly ordered chain:
    /// work detached while an earlier flight is registered runs *after* that flight instead of
    /// being merged into it or dropped. Merging is impossible — a flight's commands, engine handle
    /// and predecessor tasks are fixed when it is created, so it can neither drain work detached
    /// later nor terminalize on a later unload's behalf — and dropping would strand exactly that
    /// work, most visibly a cancelled authority recovery that nothing would then wait for. Each
    /// link keeps its own waiters; only the tail is registered, so the root stays fenced until the
    /// whole chain has drained.
    func startCodemapCleanup(
        _ detached: DetachedCodemapSession
    ) -> CodemapCleanupFlight {
        let rootID = detached.authority.rootEpoch.rootID
        let predecessor = codemapCleanupFlightsByRootID[rootID]
        let cleanupID = UUID()
        let task = Task(priority: .utility) { [weak self] in
            if let predecessor {
                await predecessor.task.value
            }
            await self?.performDetachedCodemapCleanup(detached)
            await self?.finishCodemapCleanup(rootID: rootID, cleanupID: cleanupID)
        }
        let flight = CodemapCleanupFlight(
            id: cleanupID,
            rootEpoch: detached.authority.rootEpoch,
            task: task
        )
        codemapCleanupFlightsByRootID[rootID] = flight
        return flight
    }

    /// Drains and terminalizes one detached session. Runs once per link of a root's cleanup chain,
    /// after every earlier link has completed.
    func performDetachedCodemapCleanup(_ detached: DetachedCodemapSession) async {
        for predecessorTask in detached.predecessorTasks {
            await predecessorTask.value
        }
        if let graphStatusTask = detached.graphStatusTask {
            await graphStatusTask.value
        }
        if let graphExecutionStatusTask = detached.graphExecutionStatusTask {
            await graphExecutionStatusTask.value
        }
        await detached.selectionGraph?.shutdown(reason: detached.graphInvalidationReason)
        if let registry = detached.registry, let routeToken = detached.routeToken {
            _ = await registry.unregister(routeToken)
        }
        if let engine = detached.engine {
            await applyCodemapInvalidationCommands(
                detached.invalidationCommands,
                rootEpoch: detached.authority.rootEpoch,
                engine: engine
            )
            for owner in detached.owners {
                _ = await engine.cancel(owner: owner)
            }
            if detached.invalidationCommands.contains(where: \.unloadsRoot) {
                await engine.unloadRoot(rootEpoch: detached.authority.rootEpoch)
            }
        }
        if let setupTask = detached.setupTask {
            _ = await setupTask.value
        }
        if let preloadLaunchTask = detached.preloadLaunchTask {
            await preloadLaunchTask.value
        }
        if let eligibilityTask = detached.eligibilityTask {
            _ = await eligibilityTask.value
        }
        if let graphIndexRetryTask = detached.graphIndexRetryTask {
            await graphIndexRetryTask.value
        }
        for demandTask in detached.demandTasks {
            await demandTask.value
        }
    }

    func applyCodemapInvalidationCommands(
        _ commands: [CodemapInvalidationCommand],
        rootEpoch: WorkspaceCodemapRootEpoch,
        engine: WorkspaceCodemapBindingEngine
    ) async {
        for command in commands {
            switch command {
            case let .modified(paths):
                _ = await engine.invalidateModified(
                    rootEpoch: rootEpoch,
                    standardizedRelativePaths: paths
                )
            case let .deleted(paths):
                _ = await engine.invalidateDeleted(
                    rootEpoch: rootEpoch,
                    standardizedRelativePaths: paths
                )
            case let .renamed(from, to):
                _ = await engine.invalidateRenamed(rootEpoch: rootEpoch, from: from, to: to)
            case .securityExcluded:
                // GraphIndex has already replaced the visible overlay slot. This command exists
                // only to route the immediate cumulative safety fence before marker publication.
                break
            case .watcherGap:
                _ = await engine.invalidateWatcherGap(rootEpoch: rootEpoch)
            case .checkout:
                _ = await engine.invalidateCheckout(rootEpoch: rootEpoch)
            case .repositoryAuthority:
                _ = await engine.invalidateRepositoryAuthority(rootEpoch: rootEpoch)
            case .catalogAdvanced:
                _ = await engine.invalidateCatalog(rootEpoch: rootEpoch)
            case .unload:
                break
            }
        }
    }

    func finishCodemapCleanup(rootID: UUID, cleanupID: UUID) {
        // Waiters joined one specific link, so a link that a later chained detach superseded still
        // has to release its own. Only the tail deregisters the root: until it does, the chain is
        // still outstanding work and the root stays fenced.
        let waiters = codemapCleanupWaitersByCleanupID.removeValue(forKey: cleanupID) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
        guard codemapCleanupFlightsByRootID[rootID]?.id == cleanupID else { return }
        let rootEpoch = codemapCleanupFlightsByRootID[rootID]?.rootEpoch
        codemapCleanupFlightsByRootID.removeValue(forKey: rootID)
        if let rootEpoch {
            // Every non-terminal detach that cancelled an authority recovery drains through a
            // chain ending here, so this is where the requirement it left behind gets its task
            // back. Suspension is the one case that cannot restart here, because the root must
            // stay idle until it is resumed; resume performs the same restart itself.
            restartCodemapCatalogRecoveryIfPending(rootEpoch: rootEpoch)
            schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: rootEpoch)
        }
    }

    func awaitCodemapCleanupFlights(rootIDs: Set<UUID>) async {
        let flights = rootIDs.compactMap { codemapCleanupFlightsByRootID[$0] }
        for flight in flights {
            await flight.task.value
        }
    }

    func awaitCodemapCleanupForExactMaterialization(rootEpoch: WorkspaceCodemapRootEpoch) async throws {
        // A detach can append another cleanup while the caller is suspended. Wait for the
        // current tail while this root lifetime is loaded. The store owns the cleanup chain.
        while rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID,
              let flight = codemapCleanupFlightsByRootID[rootEpoch.rootID]
        {
            try await waitForCodemapCleanupFlight(flight)
        }
        try Task.checkCancellation()
    }

    func waitForCodemapCleanupFlight(_ flight: CodemapCleanupFlight) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard codemapCleanupFlightsByRootID[flight.rootEpoch.rootID]?.id == flight.id else {
                    continuation.resume()
                    return
                }
                codemapCleanupWaitersByCleanupID[flight.id, default: [:]][waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelCodemapCleanupWaiter(cleanupID: flight.id, waiterID: waiterID) }
        }
        try Task.checkCancellation()
    }

    func cancelCodemapCleanupWaiter(cleanupID: UUID, waiterID: UUID) {
        guard let continuation = codemapCleanupWaitersByCleanupID[cleanupID]?
            .removeValue(forKey: waiterID)
        else { return }
        if codemapCleanupWaitersByCleanupID[cleanupID]?.isEmpty == true {
            codemapCleanupWaitersByCleanupID.removeValue(forKey: cleanupID)
        }
        continuation.resume(throwing: CancellationError())
    }

    func beginCodemapRootMutationFence(
        rootID: UUID,
        command: CodemapInvalidationCommand,
        cancelCleanupWaitWithCaller: Bool = false
    ) async -> CodemapRootMutationFenceToken? {
        guard let initialState = rootStatesByID[rootID] else { return nil }
        let rootEpoch = WorkspaceCodemapRootEpoch(
            rootID: rootID,
            rootLifetimeID: initialState.lifetimeID
        )
        let token: CodemapRootMutationFenceToken
        while true {
            guard await waitForCodemapRootMutationFenceIfNeeded(rootEpoch: rootEpoch),
                  !Task.isCancelled,
                  rootStatesByID[rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else {
                return nil
            }
            if codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) {
                token = CodemapRootMutationFenceToken(id: UUID(), rootEpoch: rootEpoch)
                codemapRootMutationFenceTokensByRootEpoch[rootEpoch] = token
                break
            }
            // Drain path work before acquiring the root fence. Retained path flights wait on an
            // already-held root fence, so installing the root fence first would make each side
            // wait for the other. After path work drains, loop back through the root-fence lane so
            // competing root mutations remain serialized.
            guard await waitForCodemapPathQuiescenceIfNeeded(rootEpoch: rootEpoch) else {
                return nil
            }
        }
        var didTransferFenceOwnership = false
        defer {
            if !didTransferFenceOwnership {
                finishCodemapRootMutationFence(token, didCommitMutation: false)
            }
        }
        await fenceCodemapRootAuthority(
            rootIDs: [rootID],
            command: command,
            cancellableCleanupEpoch: cancelCleanupWaitWithCaller ? rootEpoch : nil
        )
        guard !Task.isCancelled,
              rootStatesByID[rootID]?.lifetimeID == rootEpoch.rootLifetimeID
        else {
            return nil
        }
        didTransferFenceOwnership = true
        return token
    }

    func codemapPathWorkIsQuiescent(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        codemapPathInvalidationFlightsByRootEpoch[rootEpoch] == nil &&
            !codemapPathFenceTokensByID.values.contains(where: { $0.rootEpoch == rootEpoch })
    }

    func waitForCodemapPathQuiescenceIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> Bool {
        while !codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) ||
                        Task.isCancelled ||
                        rootStatesByID[rootEpoch.rootID]?.lifetimeID != rootEpoch.rootLifetimeID
                    {
                        continuation.resume()
                    } else {
                        codemapPathQuiescenceWaitersByRootEpoch[rootEpoch, default: [:]][waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelCodemapPathQuiescenceWaiter(rootEpoch: rootEpoch, waiterID: waiterID) }
            }
            guard !Task.isCancelled,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return false }
        }
        return true
    }

    func cancelCodemapPathQuiescenceWaiter(
        rootEpoch: WorkspaceCodemapRootEpoch,
        waiterID: UUID
    ) {
        guard let continuation = codemapPathQuiescenceWaitersByRootEpoch[rootEpoch]?
            .removeValue(forKey: waiterID)
        else { return }
        if codemapPathQuiescenceWaitersByRootEpoch[rootEpoch]?.isEmpty == true {
            codemapPathQuiescenceWaitersByRootEpoch.removeValue(forKey: rootEpoch)
        }
        continuation.resume()
    }

    func resumeCodemapPathQuiescenceWaitersIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        guard codemapPathWorkIsQuiescent(rootEpoch: rootEpoch) else { return }
        let waiters = codemapPathQuiescenceWaitersByRootEpoch.removeValue(forKey: rootEpoch) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func waitForCodemapRootMutationFenceIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> Bool {
        while codemapRootMutationFenceTokensByRootEpoch[rootEpoch] != nil {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if codemapRootMutationFenceTokensByRootEpoch[rootEpoch] == nil || Task.isCancelled {
                        continuation.resume()
                    } else {
                        codemapRootMutationFenceWaitersByRootEpoch[rootEpoch, default: [:]][waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelCodemapRootMutationFenceWaiter(rootEpoch: rootEpoch, waiterID: waiterID) }
            }
            guard !Task.isCancelled,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else { return false }
        }
        return true
    }

    func cancelCodemapRootMutationFenceWaiter(
        rootEpoch: WorkspaceCodemapRootEpoch,
        waiterID: UUID
    ) {
        guard let continuation = codemapRootMutationFenceWaitersByRootEpoch[rootEpoch]?
            .removeValue(forKey: waiterID)
        else { return }
        if codemapRootMutationFenceWaitersByRootEpoch[rootEpoch]?.isEmpty == true {
            codemapRootMutationFenceWaitersByRootEpoch.removeValue(forKey: rootEpoch)
        }
        continuation.resume()
    }

    func finishCodemapRootMutationFence(
        _ token: CodemapRootMutationFenceToken?,
        didCommitMutation: Bool
    ) {
        guard let token,
              codemapRootMutationFenceTokensByRootEpoch[token.rootEpoch] == token
        else { return }
        codemapRootMutationFenceTokensByRootEpoch.removeValue(forKey: token.rootEpoch)
        // Root fencing detaches the previous authority before the mutation begins. Restore
        // preload even when the disk operation fails; successful mutations observe the same
        // post-publication scheduling point.
        if rootStatesByID[token.rootEpoch.rootID]?.lifetimeID == token.rootEpoch.rootLifetimeID {
            codemapGraphIndexBuildReschedulePendingRootEpochs.insert(token.rootEpoch)
        }
        _ = didCommitMutation
        let waiters = codemapRootMutationFenceWaitersByRootEpoch.removeValue(forKey: token.rootEpoch) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: token.rootEpoch)
    }

    func schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) {
        if codemapGenerationIsSuspended(rootEpoch: rootEpoch) {
            codemapGraphIndexBuildReschedulePendingRootEpochs.remove(rootEpoch)
            return
        }
        guard codemapGraphIndexBuildReschedulePendingRootEpochs.contains(rootEpoch),
              !codemapRootWorkIsFenced(rootEpoch: rootEpoch),
              codemapPathInvalidationFlightsByRootEpoch[rootEpoch] == nil,
              !codemapPathFenceTokensByID.values.contains(where: { $0.rootEpoch == rootEpoch }),
              rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
        else { return }
        codemapGraphIndexBuildReschedulePendingRootEpochs.remove(rootEpoch)
        scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: rootEpoch)
    }

    func fenceCodemapRootAuthority(
        rootIDs: [UUID],
        command: CodemapInvalidationCommand,
        cancellableCleanupEpoch: WorkspaceCodemapRootEpoch? = nil
    ) async {
        let loadedRootIDs = Set(rootIDs.filter { rootStatesByID[$0] != nil })
        guard !loadedRootIDs.isEmpty else { return }
        let affectedRootEpochs = Set(codemapSessionsByRootEpoch.keys)
            .union(codemapGraphIndexBuildLaunchesByRootEpoch.keys)
            .union(codemapEligibilityFlightsByRootEpoch.keys)
            .union(codemapCompletedEligibilityByRootEpoch.keys)
            .union(codemapGraphIndexBuildRetriesByRootEpoch.keys)
            .union(codemapAuthorityGenerationsByRootEpoch.keys)
            .filter { loadedRootIDs.contains($0.rootID) }
        if case .watcherGap = command {
            for rootEpoch in affectedRootEpochs {
                if let engine = codemapSessionsByRootEpoch[rootEpoch]?.engine {
                    _ = await engine.invalidateWatcherGap(rootEpoch: rootEpoch)
                } else {
                    // Terminal eligibility roots do not own a binding engine yet. Preserve their
                    // store-owned retry path while graph-bearing roots reconcile through the
                    // engine-owned pull loop above. A watcher gap invalidates the prior terminal
                    // classification, so retire both its launch and stable setup disposition.
                    _ = cancelCodemapGraphIndexBuildLaunchForInvalidation(rootEpoch: rootEpoch)
                    codemapCompletedEligibilityByRootEpoch.removeValue(forKey: rootEpoch)
                    if var session = codemapSessionsByRootEpoch[rootEpoch], session.engine == nil {
                        session.setupTask?.cancel()
                        session.setupTask = nil
                        session.setupDisposition = nil
                        codemapSessionsByRootEpoch[rootEpoch] = session
                    }
                    codemapGraphIndexBuildReschedulePendingRootEpochs.insert(rootEpoch)
                    schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: rootEpoch)
                }
            }
            return
        }
        for rootEpoch in affectedRootEpochs {
            let previousGeneration = codemapAuthorityGenerationsByRootEpoch[rootEpoch]
            let cleanup = detachCodemapSession(
                rootEpoch: rootEpoch,
                invalidationCommands: [command]
            )
            if cleanup == nil,
               let previousGeneration,
               codemapAuthorityGenerationsByRootEpoch[rootEpoch] == previousGeneration
            {
                advanceCodemapGraphIndexInvalidationGeneration(rootEpoch: rootEpoch)
                codemapAuthorityGenerationsByRootEpoch[rootEpoch] = previousGeneration == .max
                    ? 0
                    : previousGeneration + 1
            }
        }
        if let cancellableCleanupEpoch {
            // Cancellation withdraws this waiter. The root mutation caller observes cancellation
            // and releases its token while store-owned cleanup continues.
            try? await awaitCodemapCleanupForExactMaterialization(rootEpoch: cancellableCleanupEpoch)
        } else {
            await awaitCodemapCleanupFlights(rootIDs: loadedRootIDs)
        }
    }

    package func fenceCodemapAuthorityForCheckoutMutation(rootIDs: [UUID]) async {
        await fenceCodemapRootAuthority(rootIDs: rootIDs, command: .checkout)
    }

    func fenceCodemapAuthorityForRepositoryAuthorityMutation(rootIDs: [UUID]) async {
        await fenceCodemapRootAuthority(rootIDs: rootIDs, command: .repositoryAuthority)
    }

    @discardableResult
    package func createFile(
        rootID: UUID,
        relativePath: String,
        content: String,
        overwrite: Bool = false,
        validating rootScope: WorkspaceLookupRootScope? = nil
    ) async throws -> WorkspaceFileCatalogMaterializationResult {
        if let rootScope {
            guard rootScopeAvailability(rootScope) == .available,
                  rootsForPathLookup(scope: rootScope).contains(where: { $0.id == rootID })
            else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
        }
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let codemapFence = beginCodemapPathFence(
            rootID: rootID,
            commands: [.modified([standardizedRelativePath])]
        )
        #if DEBUG
            let postDiskWriteHandler = createFilePostDiskWriteHandlerForTesting
        #endif
        var didCommitCatalogMutation = false
        var retainedFenceUntilMutationDrain = false
        defer {
            if !retainedFenceUntilMutationDrain {
                releaseCodemapPathFence(
                    codemapFence,
                    didCommitMutation: didCommitCatalogMutation
                )
            }
        }
        do {
            try await state.service.createFile(
                atRelativePath: standardizedRelativePath,
                content: content,
                overwrite: overwrite
            )
        } catch is CancellationError {
            retainedFenceUntilMutationDrain = true
            retainCodemapPathFenceUntilMutationDrain(
                codemapFence,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        }
        #if DEBUG
            if let postDiskWriteHandler {
                try await postDiskWriteHandler(rootID, standardizedRelativePath)
            }
        #endif
        let result = try await materializeCatalogFileAfterDiskWrite(
            rootID: rootID,
            relativePath: standardizedRelativePath,
            codemapPathLocalMutation: true
        )
        if case .materialized = result {
            didCommitCatalogMutation = true
        }
        return result
    }

    @discardableResult
    package func editFile(
        rootID: UUID,
        relativePath: String,
        newContent: String,
        expectedOriginalContent: String? = nil
    ) async throws -> WorkspaceFileCatalogMaterializationResult? {
        let state = try state(for: rootID)
        let expectedLifetimeID = state.lifetimeID
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let codemapFence = beginCodemapPathFence(
            rootID: rootID,
            commands: [.modified([standardizedRelativePath])]
        )
        var didCommitCodemapMutation = false
        var retainedFenceUntilMutationDrain = false
        defer {
            if !retainedFenceUntilMutationDrain {
                releaseCodemapPathFence(
                    codemapFence,
                    didCommitMutation: didCommitCodemapMutation
                )
            }
        }
        let deferredPublicationToken: FileSystemDeferredEditPublicationToken
        do {
            let token = if let expectedOriginalContent {
                try await state.service.editFileIfUnchanged(
                    atRelativePath: standardizedRelativePath,
                    newContent: newContent,
                    expectedOriginalContent: expectedOriginalContent,
                    modificationPublicationPolicy: .deferSyntheticModificationToSuccessfulCaller
                )
            } else {
                try await state.service.editFile(
                    atRelativePath: standardizedRelativePath,
                    newContent: newContent,
                    modificationPublicationPolicy: .deferSyntheticModificationToSuccessfulCaller
                )
            }
            guard let token else {
                throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                    "store-owned edit completed without a deferred modification publication token"
                )
            }
            deferredPublicationToken = token
            didCommitCodemapMutation = true
        } catch is CancellationError {
            retainedFenceUntilMutationDrain = true
            retainCodemapPathFenceUntilMutationDrain(
                codemapFence,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        } catch FileSystemError.fileNotFound {
            didCommitCodemapMutation = withCodemapPathLocalCatalogMutation(rootID: rootID) {
                pruneCatalogFileMissingOnDisk(
                    rootID: rootID,
                    relativePath: standardizedRelativePath,
                    publishDelta: true
                )
            }
            throw FileSystemError.fileNotFound
        }

        do {
            #if DEBUG
                if let storeEditDeferredPublicationDidRegisterHandler {
                    await storeEditDeferredPublicationDidRegisterHandler(rootID, standardizedRelativePath)
                }
            #endif
            try Task.checkCancellation()
            guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }

            let result: WorkspaceFileCatalogMaterializationResult?
            let publishedCanonicalModification: Bool
            if let file = file(rootID: rootID, relativePath: standardizedRelativePath) {
                invalidateSearchContent(file)
                publishedCanonicalModification = isDiscoverableFileID(file.id)
                if publishedCanonicalModification {
                    publishAppliedIndexEvent(root: state.root, modifiedFileIDs: [file.id])
                    #if DEBUG
                        WorkspaceApplyEditsRebaseProbeHooks.recordStoreModification(
                            rootID: rootID,
                            fileID: file.id,
                            generation: appliedIndexGenerationsByRootID[rootID] ?? 0
                        )
                    #endif
                }
                result = .materialized(file)
            } else {
                let materialization = try await materializeCatalogFileAfterDiskWrite(
                    rootID: rootID,
                    relativePath: standardizedRelativePath,
                    codemapPathLocalMutation: true
                )
                result = materialization
                switch materialization {
                case let .materialized(file):
                    publishedCanonicalModification = isDiscoverableFileID(file.id)
                case .ineligible:
                    publishedCanonicalModification = false
                }
            }

            await state.service.resolveDeferredEditPublication(
                deferredPublicationToken,
                resolution: publishedCanonicalModification
                    ? .callerPublishedCanonicalModification
                    : .publishSyntheticFallback
            )
            return result
        } catch {
            await state.service.resolveDeferredEditPublication(
                deferredPublicationToken,
                resolution: .publishSyntheticFallback
            )
            throw error
        }
    }

    package func moveFile(rootID: UUID, from oldRelativePath: String, to newRelativePath: String) async throws {
        let state = try state(for: rootID)
        let oldPath = StandardizedPath.relative(oldRelativePath)
        let newPath = StandardizedPath.relative(newRelativePath)
        let codemapFence = beginCodemapPathFence(
            rootID: rootID,
            commands: [.renamed(from: oldPath, to: newPath)]
        )
        var didCommitCodemapMutation = false
        var retainedFenceUntilMutationDrain = false
        defer {
            if !retainedFenceUntilMutationDrain {
                releaseCodemapPathFence(
                    codemapFence,
                    didCommitMutation: didCommitCodemapMutation
                )
            }
        }
        let oldFile = file(rootID: rootID, relativePath: oldPath)
        let oldFileWasDiscoverable = oldFile.map { isDiscoverableFileID($0.id) } ?? false
        do {
            try await state.service.moveFile(
                atRelativePath: oldPath,
                toRelativePath: newPath
            )
        } catch is CancellationError {
            retainedFenceUntilMutationDrain = true
            retainCodemapPathFenceUntilMutationDrain(
                codemapFence,
                service: state.service,
                relativePaths: [oldPath, newPath]
            )
            throw CancellationError()
        }
        didCommitCodemapMutation = true
        let destinationRegistration = await state.service.beginExplicitlyManagedRegularFileRegistration(relativePath: newPath)
        var pendingRegistrationToken = destinationRegistration.token
        do {
            try Task.checkCancellation()
            guard let currentState = rootStatesByID[rootID],
                  currentState.lifetimeID == state.lifetimeID,
                  currentState.service === state.service
            else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
            let destinationManagedOnly: Bool
            switch destinationRegistration.eligibility {
            case .eligible:
                destinationManagedOnly = false
            case .ineligible(.ignored):
                destinationManagedOnly = true
            case let .ineligible(reason):
                throw WorkspaceFileContextStoreError.catalogMaterializationFailed("moved file is not catalog-eligible at destination: \(reason.description)")
            }
            withCodemapPathLocalCatalogMutation(rootID: rootID) {
                removeFile(relativePath: oldPath, rootID: rootID)
                indexFile(relativePath: newPath, root: state.root, managedOnly: destinationManagedOnly)
                publishAppliedIndexEvent(
                    root: state.root,
                    upsertedFiles: destinationManagedOnly ? [] : (file(rootID: rootID, relativePath: newPath).map { [$0] } ?? []),
                    removedFileIDs: oldFileWasDiscoverable ? (oldFile.map { [$0.id] } ?? []) : [],
                    removedFilePaths: oldFileWasDiscoverable ? (oldFile.map { [$0.standardizedRelativePath] } ?? []) : []
                )
            }
            if let token = pendingRegistrationToken {
                _ = await state.service.commitExplicitlyManagedRegularFileRegistration(token)
                pendingRegistrationToken = nil
            }
        } catch {
            if let pendingRegistrationToken {
                _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
            }
            throw error
        }
    }

    package func deleteFile(rootID: UUID, relativePath: String) async throws {
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let codemapFence = beginCodemapPathFence(
            rootID: rootID,
            commands: [.deleted([standardizedRelativePath])]
        )
        var didCommitCodemapMutation = false
        var retainedFenceUntilMutationDrain = false
        defer {
            if !retainedFenceUntilMutationDrain {
                releaseCodemapPathFence(
                    codemapFence,
                    didCommitMutation: didCommitCodemapMutation
                )
            }
        }
        let oldFile = file(rootID: rootID, relativePath: standardizedRelativePath)
        let oldFileWasDiscoverable = oldFile.map { isDiscoverableFileID($0.id) } ?? false
        do {
            try await state.service.deleteFile(atRelativePath: standardizedRelativePath)
        } catch is CancellationError {
            retainedFenceUntilMutationDrain = true
            retainCodemapPathFenceUntilMutationDrain(
                codemapFence,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        } catch FileSystemError.fileNotFound {
            if oldFile != nil {
                didCommitCodemapMutation = withCodemapPathLocalCatalogMutation(rootID: rootID) {
                    pruneCatalogFileMissingOnDisk(
                        rootID: rootID,
                        relativePath: standardizedRelativePath,
                        publishDelta: true
                    )
                }
            }
            throw FileSystemError.fileNotFound
        }
        didCommitCodemapMutation = true
        withCodemapPathLocalCatalogMutation(rootID: rootID) {
            removeFile(relativePath: standardizedRelativePath, rootID: rootID)
            if let oldFile, oldFileWasDiscoverable {
                publishAppliedIndexEvent(root: state.root, removedFileIDs: [oldFile.id], removedFilePaths: [oldFile.standardizedRelativePath])
            }
        }
    }

    package func moveItemToTrash(rootID: UUID, relativePath: String) async throws {
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let oldFile = file(rootID: rootID, relativePath: standardizedRelativePath)
        let oldFileWasDiscoverable = oldFile.map { isDiscoverableFileID($0.id) } ?? false
        let oldFolder = folder(rootID: rootID, relativePath: standardizedRelativePath)
        let oldFolderWasDiscoverable = oldFolder.map { isDiscoverableFolderID($0.id) } ?? false
        let affectedPaths: Set<String> = if oldFolder != nil {
            Set(state.fileIDsByRelativePath.keys.filter {
                $0 == standardizedRelativePath || $0.hasPrefix(standardizedRelativePath + "/")
            })
        } else {
            [standardizedRelativePath]
        }
        let codemapFence = beginCodemapPathFence(
            rootID: rootID,
            commands: [.deleted(affectedPaths)]
        )
        var didCommitCodemapMutation = false
        var retainedFenceUntilMutationDrain = false
        defer {
            if !retainedFenceUntilMutationDrain {
                releaseCodemapPathFence(
                    codemapFence,
                    didCommitMutation: didCommitCodemapMutation
                )
            }
        }
        do {
            try await state.service.moveItemToTrash(atRelativePath: standardizedRelativePath)
        } catch is CancellationError {
            retainedFenceUntilMutationDrain = true
            retainCodemapPathFenceUntilMutationDrain(
                codemapFence,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        } catch FileSystemError.fileNotFound {
            if oldFile != nil || oldFolder != nil {
                didCommitCodemapMutation = withCodemapPathLocalCatalogMutation(rootID: rootID) {
                    pruneCatalogItemMissingOnDisk(
                        rootID: rootID,
                        relativePath: standardizedRelativePath,
                        publishDelta: true
                    )
                }
            }
            throw FileSystemError.fileNotFound
        }
        didCommitCodemapMutation = true
        withCodemapPathLocalCatalogMutation(rootID: rootID) {
            if let oldFile {
                removeFile(relativePath: standardizedRelativePath, rootID: rootID)
                if oldFileWasDiscoverable {
                    publishAppliedIndexEvent(root: state.root, removedFileIDs: [oldFile.id], removedFilePaths: [oldFile.standardizedRelativePath])
                }
            } else if let oldFolder {
                let removal = removeFolderTree(relativePath: standardizedRelativePath, rootID: rootID)
                publishAppliedIndexEvent(
                    root: state.root,
                    removedFileIDs: removal.fileIDs,
                    removedFolderIDs: removal.folderIDs.isEmpty && oldFolderWasDiscoverable ? [oldFolder.id] : removal.folderIDs,
                    removedFilePaths: removal.filePaths,
                    removedFolderPaths: removal.folderPaths.isEmpty && oldFolderWasDiscoverable ? [oldFolder.standardizedRelativePath] : removal.folderPaths
                )
            }
        }
    }
}
