import Foundation
import OSLog
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptPersistence
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore

package actor WorkspaceCodemapBindingEngine {
    let runtime: CodeMapArtifactRuntime
    let capabilityService: WorkspaceCodemapRootCapabilityService
    let identityService: GitBlobIdentityService
    let materializationService: GitBlobSourceMaterializationService
    let sourceReader: WorkspaceCodemapValidatedSourceReaderClient
    let catalogClient: WorkspaceCodemapBindingCatalogClient
    let overlay: WorkspaceCodemapLiveOverlay
    let selectionGraphFactory: WorkspaceCodemapSelectionGraphFactory
    let policy: WorkspaceCodemapBindingEnginePolicy
    let hooks: WorkspaceCodemapBindingEngineHooks
    let graphPullPause: WorkspaceCodemapGraphPullPause
    var graphPullPauses: [WorkspaceCodemapRootEpoch: GraphPullPauseState] = [:]
    var graphFlushWaiters: [WorkspaceCodemapRootEpoch: [GraphFlushWaiter]] = [:]
    let globalCodeMapsDisabled: @Sendable () async -> Bool
    var manifestPublicationDisabled = false
    var globalDisableRefreshID = UUID()
    var globalDisableRefreshTask: Task<[Task<Void, Never>], Never>?
    let manifestWriterRetryWaiter: WorkspaceCodemapManifestWriterRetryWaiter
    let uptimeNanoseconds: @Sendable () -> UInt64
    let accessEpochSeconds: @Sendable () -> UInt64
    var roots: [WorkspaceCodemapRootEpoch: RootRecord] = [:]
    var activeRequests: [UUID: ActiveRequest] = [:]
    var drainingRequestTasks: [UUID: Task<Void, Never>] = [:]
    var queuedRequests: [UUID: QueuedRequest] = [:]
    var queueOrder: [UUID] = []
    var nextQueueOrdinal: UInt64 = 1
    var nextAdmissionOrdinal: UInt64 = 1
    var rootLastAdmission: [WorkspaceCodemapRootEpoch: UInt64] = [:]
    var ownerLastAdmission: [OwnerKey: UInt64] = [:]
    var consecutiveDemandAdmissions = 0
    var manifestWriters: [CodeMapRootManifestNamespace: ManifestWriterState] = [:]
    var pendingManifestWaiterInstalls: Set<UUID> = []
    var cancelledManifestWaiterInstalls: Set<UUID> = []
    var adoptionReservations: [PipelineScope: AdoptionReservation] = [:]
    var retainedAdoptions: [PipelineScope: AdoptionReservation] = [:]
    var manifestAdoptionOperations: [PipelineScope: ManifestAdoptionOperation] = [:]
    var drainingManifestAdoptionTasks: [UUID: Task<ManifestAdoptionOutcome, Never>] = [:]
    var graphIndexJobs: [WorkspaceCodemapRootEpoch: GraphIndexJob] = [:]
    var selectionGraphsByRootEpoch: [WorkspaceCodemapRootEpoch: WorkspaceCodemapSelectionGraph] = [:]
    var graphPullTasksByRootEpoch: [
        WorkspaceCodemapRootEpoch: (id: UUID, task: Task<Void, Never>)
    ] = [:]
    var latestOverlayContributionGenerationByRootEpoch: [
        WorkspaceCodemapRootEpoch: WorkspaceCodemapSelectionGraphContributionGeneration
    ] = [:]
    var graphIndexAdmissionQueue: [GraphIndexAdmissionWaiter] = []
    var activeGraphIndexJobIDs: Set<UUID> = []
    var graphIndexWatchdogTasks: [UUID: Task<Void, Never>] = [:]
    /// File faults outlive one job, so an unrelated edit does not make a bad file cost its retries again.
    var graphIndexFileFaults: [WorkspaceCodemapRootEpoch: [UUID: GraphIndexFileFaultRecord]] = [:]
    var graphIndexSlowRetries: [WorkspaceCodemapRootEpoch: GraphIndexSlowRetry] = [:]
    let slowRetrySchedule: WorkspaceCodemapSlowRetrySchedule
    var graphIndexExecutionContinuations: [
        UUID: (
            rootEpoch: WorkspaceCodemapRootEpoch,
            continuation: AsyncStream<WorkspaceCodemapGraphIndexExecutionReport>.Continuation
        )
    ] = [:]
    var prioritizedGraphIndexRootEpoch: WorkspaceCodemapRootEpoch?
    var graphIndexManifestStagedByteCount: UInt64 = 0
    var drainingGraphIndexTasks: [UUID: Task<Void, Never>] = [:]
    var drainingGraphIndexResources: [UUID: WorkspaceCodemapGraphIndexResourceAccounting] = [:]
    var drainingGraphIndexRootEpochs: [UUID: WorkspaceCodemapRootEpoch] = [:]
    var nextGraphIndexQueueOrdinal: UInt64 = 1
    var graphIndexRootLastAdmission: [WorkspaceCodemapRootEpoch: UInt64] = [:]
    var registrationOperations: Set<UUID> = []
    var replacementCancelledRegistrationAttemptIDs: Set<UUID> = []
    var registrationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    var isShuttingDown = false
    var shutdownComplete = false
    var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    var counters = WorkspaceCodemapBindingEngineCounters()
    #if DEBUG
        struct DebugGraphIndexAdmissionHold {
            let rootEpoch: WorkspaceCodemapRootEpoch
            let expiryTask: Task<Void, Never>
        }

        actor DebugGraphIndexNonCooperativeWorkerGate {
            private var isReleased = false
            private var continuation: CheckedContinuation<Void, Never>?

            func wait() async {
                guard !isReleased else { return }
                await withCheckedContinuation { continuation in
                    if isReleased {
                        continuation.resume()
                    } else {
                        self.continuation = continuation
                    }
                }
            }

            func release() {
                isReleased = true
                continuation?.resume()
                continuation = nil
            }
        }

        var debugGraphIndexAdmissionHolds: [UUID: DebugGraphIndexAdmissionHold] = [:]
        var debugGraphIndexNonCooperativeWorkerGates: [
            UUID: DebugGraphIndexNonCooperativeWorkerGate
        ] = [:]
        var debugGraphIndexEventRing = WorkspaceCodemapGraphIndexDebugEventRing()
        var debugGraphIndexAdmissionEnqueuedAtNanoseconds: [UUID: UInt64] = [:]
        var debugGraphIndexQueueWaitMillisecondsByRootEpoch: [
            WorkspaceCodemapRootEpoch: [UInt64]
        ] = [:]
        var debugGraphIndexQueueWaitSampleOrdinalByRootEpoch: [
            WorkspaceCodemapRootEpoch: UInt64
        ] = [:]
        var debugManifestFailureCountsByRootEpoch: [
            WorkspaceCodemapRootEpoch: [WorkspaceCodemapManifestFailureReason: UInt64]
        ] = [:]
        var debugLastManifestFailureByRootEpoch: [
            WorkspaceCodemapRootEpoch: WorkspaceCodemapManifestFailureDiagnostic
        ] = [:]
        let debugManifestWriterEngineID = UUID()
        var debugManifestWriterLiveTaskCount = 0
        var debugManifestWriterAccountingComplete = true
        var debugManifestWriterTasks: [UUID: CodemapManifestWriterTaskSnapshot] = [:]
        var debugManifestMeasurementsByRootEpoch: [
            WorkspaceCodemapRootEpoch: [
                WorkspaceCodemapManifestMeasurementOrigin: WorkspaceCodemapManifestMeasurementAggregate
            ]
        ] = [:]
    #endif

    package init(
        runtime: CodeMapArtifactRuntime,
        services: WorkspaceCodemapBindingEngineServices,
        sourceReader: WorkspaceCodemapValidatedSourceReaderClient,
        catalogClient: WorkspaceCodemapBindingCatalogClient = .unavailable,
        overlay: WorkspaceCodemapLiveOverlay = WorkspaceCodemapLiveOverlay(),
        selectionGraphFactory: WorkspaceCodemapSelectionGraphFactory = .production,
        policy: WorkspaceCodemapBindingEnginePolicy = .default,
        hooks: WorkspaceCodemapBindingEngineHooks = .none,
        graphPullPause: WorkspaceCodemapGraphPullPause = .production,
        manifestWriterRetryWaiter: WorkspaceCodemapManifestWriterRetryWaiter = .production,
        slowRetrySchedule: WorkspaceCodemapSlowRetrySchedule = .production,
        globalCodeMapsDisabled: @escaping @Sendable () async -> Bool = { false },
        initialQueueOrdinal: UInt64 = 1,
        initialAdmissionOrdinal: UInt64 = 1,
        initialCounterValue: UInt64 = 0,
        uptimeNanoseconds: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        },
        accessEpochSeconds: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, Date().timeIntervalSince1970))
        }
    ) {
        self.runtime = runtime
        capabilityService = services.capability
        identityService = services.identity
        materializationService = services.materialization
        self.sourceReader = sourceReader
        self.catalogClient = catalogClient
        self.overlay = overlay
        self.selectionGraphFactory = selectionGraphFactory
        self.policy = policy
        self.hooks = hooks
        self.graphPullPause = graphPullPause
        self.manifestWriterRetryWaiter = manifestWriterRetryWaiter
        self.slowRetrySchedule = slowRetrySchedule
        self.globalCodeMapsDisabled = globalCodeMapsDisabled
        nextQueueOrdinal = max(1, initialQueueOrdinal)
        nextAdmissionOrdinal = max(1, initialAdmissionOrdinal)
        counters = WorkspaceCodemapBindingEngineCounters(initialValue: initialCounterValue)
        self.uptimeNanoseconds = uptimeNanoseconds
        self.accessEpochSeconds = accessEpochSeconds
    }

    package func refreshGlobalCodeMapsDisabled() async {
        // Order setting reads/application across independent window observers. Callers
        // must not resume setup while a newer refresh is still waiting to apply OFF.
        let refreshID = UUID()
        globalDisableRefreshID = refreshID
        let predecessor = globalDisableRefreshTask
        let refreshTask = Task {
            if let predecessor { _ = await predecessor.value }
            return await applyGlobalCodeMapsDisabled()
        }
        globalDisableRefreshTask = refreshTask
        let tasks = await refreshTask.value
        if globalDisableRefreshID == refreshID { globalDisableRefreshTask = nil }
        // Drain outside the ordered state update: OFF may resume while an ON-era
        // synchronous transaction is finishing, without stale cleanup cancelling it.
        for task in tasks {
            await task.value
        }
    }

    func applyGlobalCodeMapsDisabled() async -> [Task<Void, Never>] {
        let disabled = await globalCodeMapsDisabled()
        guard manifestPublicationDisabled != disabled else { return [] }
        manifestPublicationDisabled = disabled
        guard disabled else { return [] }
        for rootEpoch in Array(graphIndexJobs.keys) {
            _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled, cancelRunning: true)
        }
        return cancelAllManifestWriters()
    }

    func manifestPublicationIsEnabled() async -> Bool {
        guard !manifestPublicationDisabled, !isShuttingDown, !Task.isCancelled else { return false }
        let disabled = await globalCodeMapsDisabled()
        return !disabled && !manifestPublicationDisabled && !isShuttingDown && !Task.isCancelled
    }

    /// Registers one loaded root. `evidence` is the store's admission evidence and is separate from
    /// the equality-bearing registration value, so a proof refresh cannot break duplicate detection.
    func registerRoot(
        _ registration: WorkspaceCodemapBindingRootRegistration,
        evidence: WorkspaceCodemapRootEligibilityEvidence? = nil,
        selectionGraph providedSelectionGraph: WorkspaceCodemapSelectionGraph? = nil
    ) async -> WorkspaceCodemapBindingRegistrationResult {
        guard await manifestPublicationIsEnabled() else { return .failed }
        guard !isShuttingDown else { return .failed }
        let operationID = UUID()
        registrationOperations.insert(operationID)
        defer { finishRegistrationOperation(operationID) }

        let rootEpoch = registration.capabilityRequest.rootEpoch
        if let current = roots[rootEpoch] {
            switch current {
            case let .registering(attempt):
                return attempt.registration == registration ? .busy : .failed
            case let .unavailable(unavailable):
                let replacesRevokedAuthority = unavailable.registration.capabilityRequest ==
                    registration.capabilityRequest &&
                    registration.catalogGeneration > unavailable.registration.catalogGeneration &&
                    registration.ingressGeneration > unavailable.registration.ingressGeneration
                // Setup can fail before a session is eligible for catalog invalidation. A
                // fresh store generation for the same binding must probe a transient failure again.
                switch unavailable.state {
                case .unresolved where unavailable.registration == registration || replacesRevokedAuthority,
                     .transientUnavailable where replacesRevokedAuthority:
                    roots.removeValue(forKey: rootEpoch)
                default:
                    return unavailable.registration == registration ? .unavailable(unavailable.state) : .failed
                }
            case let .eligible(session):
                return session.registration == registration ? .exactDuplicate : .failed
            }
        }
        guard registration.catalogGeneration > 0,
              registration.ingressGeneration > 0,
              roots.count < policy.maximumRootCount
        else {
            recordBusy(rootEpoch)
            return .busy
        }

        let attempt = RegistrationAttempt(id: UUID(), registration: registration, cancelled: false)
        roots[rootEpoch] = .registering(attempt)
        incrementCounter(\.capabilityResolutions)
        var capabilityState = await capabilityService.resolve(
            root: registration.capabilityRequest,
            evidence: evidence
        )
        guard !Task.isCancelled, registrationAttemptIsCurrent(attempt, rootEpoch: rootEpoch) else {
            await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
            finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
            return .failed
        }
        if case .transientUnavailable = capabilityState,
           policy.maximumCapabilityRetryCount == 1
        {
            incrementCounter(\.capabilityRetries)
            emit(.capabilityTransientRetry, rootEpoch: rootEpoch)
            capabilityState = await capabilityService.reload(
                root: registration.capabilityRequest,
                evidence: evidence
            )
            guard !Task.isCancelled, registrationAttemptIsCurrent(attempt, rootEpoch: rootEpoch) else {
                await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
                finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
                return .failed
            }
        }
        guard case let .eligible(capability) = capabilityState else {
            guard registrationAttemptIsCurrent(attempt, rootEpoch: rootEpoch) else {
                await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
                finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
                return .failed
            }
            roots[rootEpoch] = .unavailable(UnavailableRoot(
                registration: registration,
                state: capabilityState
            ))
            switch capabilityState {
            case .terminalUnavailable:
                emit(.capabilityTerminalUnavailable, rootEpoch: rootEpoch)
            default:
                emit(.failure, rootEpoch: rootEpoch)
            }
            return .unavailable(capabilityState)
        }

        let registrationDisposition = await overlay.register(
            capability: capabilityState,
            catalogGeneration: registration.catalogGeneration
        )
        guard !Task.isCancelled, registrationAttemptIsCurrent(attempt, rootEpoch: rootEpoch) else {
            await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
            _ = await overlay.unregister(rootEpoch: rootEpoch)
            await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
            finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
            return .failed
        }
        switch registrationDisposition {
        case .registered, .exactDuplicate:
            break
        case .busy:
            await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
            finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
            recordBusy(rootEpoch)
            return .busy
        case .rejected:
            await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
            finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
            recordFailure(rootEpoch)
            return .failed
        }

        // Only Git roots have a manifest lifecycle, so only Git roots register a writer session.
        let manifestSession: ManifestSession
        switch capability {
        case .git:
            do {
                manifestSession = try await .git(runtime.manifestStore.registerManifestWriterSession())
            } catch {
                await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
                _ = await overlay.unregister(rootEpoch: rootEpoch)
                await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
                finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
                recordFailure(rootEpoch)
                return .failed
            }
        case .filesystem:
            manifestSession = .notApplicable
        }
        guard !Task.isCancelled, registrationAttemptIsCurrent(attempt, rootEpoch: rootEpoch) else {
            if let writerSession = manifestSession.writerSession {
                await runtime.manifestStore.endManifestWriterSession(writerSession)
            }
            await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
            _ = await overlay.unregister(rootEpoch: rootEpoch)
            await releaseCapabilityAfterRegistrationFailure(attempt, rootEpoch: rootEpoch)
            finishRegistrationAttempt(attempt, rootEpoch: rootEpoch)
            return .failed
        }
        roots[rootEpoch] = .eligible(Session(
            id: UUID(),
            registration: registration,
            capability: capability,
            manifest: manifestSession,
            pipelines: [:],
            pathGenerations: [:],
            generation: 1,
            invalidationGeneration: 1
        ))
        let graph = providedSelectionGraph ?? selectionGraphFactory.make(rootEpoch: rootEpoch)
        selectionGraphsByRootEpoch[rootEpoch] = graph
        await graph.installReconciliationExpiryHandler { [weak self] in
            await self?.graphReconciliationDidExpire(rootEpoch: rootEpoch)
        }
        let pullTaskID = UUID()
        let pullTask = Task(priority: .utility) {
            await self.runGraphPullLoop(rootEpoch: rootEpoch, graph: graph)
            self.graphPullLoopDidFinish(rootEpoch: rootEpoch, taskID: pullTaskID)
        }
        graphPullTasksByRootEpoch[rootEpoch] = (pullTaskID, pullTask)
        emit(.capabilityEligible, rootEpoch: rootEpoch)
        return .registered(adoptedReadyCount: 0)
    }

    func selectionGraph(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapSelectionGraph? {
        selectionGraphsByRootEpoch[rootEpoch]
    }

    func runGraphPullLoop(
        rootEpoch: WorkspaceCodemapRootEpoch,
        graph: WorkspaceCodemapSelectionGraph
    ) async {
        let notifications = await overlay.graphChangeNotifications(rootEpoch: rootEpoch)
        var shouldPull = true
        var iterator = notifications.makeAsyncIterator()
        while !Task.isCancelled {
            if shouldPull {
                let accounting = await graph.incrementalAccounting()
                // The graph is this root's only change consumer; acknowledging its applied
                // generation lets the overlay prune the changed set instead of forcing a resync.
                await overlay.acknowledgeGraphChanges(
                    rootEpoch: rootEpoch,
                    through: accounting.appliedGeneration
                )
                let changes = await overlay.graphChanges(
                    rootEpoch: rootEpoch,
                    since: accounting.appliedGeneration
                )
                switch changes {
                case let .unchanged(generation):
                    await graph.observe(generation: generation)
                    await settleGraphFlushWaiters(rootEpoch: rootEpoch, graph: graph)
                    shouldPull = false
                case let .revoked(reason):
                    await graph.shutdown(reason: reason)
                    return
                case let .diff(_, _, _, generation):
                    await graph.observe(generation: generation)
                    let applyStarted = DispatchTime.now().uptimeNanoseconds
                    let disposition = await graph.apply(changes)
                    switch disposition {
                    case .committed:
                        await settleGraphFlushWaiters(rootEpoch: rootEpoch, graph: graph)
                        // While coverage is incomplete (bulk indexing), pull again after a
                        // bounded pause so more changes coalesce into the next commit. The
                        // overlay answers from current state, so a wakeup arriving during the
                        // apply or the pause cannot be lost. Interactive updates after indexing
                        // completes are pulled immediately, and a flush request (for example
                        // before graph-index completion is reported) ends the pause at once.
                        if await graph.incrementalAccounting().coverage?.isComplete != true {
                            let finished = DispatchTime.now().uptimeNanoseconds
                            await pauseGraphPull(
                                rootEpoch: rootEpoch,
                                applyNanoseconds: finished >= applyStarted ? finished - applyStarted : 0
                            )
                        }
                        shouldPull = true
                    case .unchanged:
                        await settleGraphFlushWaiters(rootEpoch: rootEpoch, graph: graph)
                        shouldPull = true
                    case .cancelled, .revoked:
                        return
                    case .rejected:
                        // A continuity failure gets exactly one authoritative checkpoint. A
                        // rejected checkpoint below is terminal, preventing a deterministic spin.
                        _ = await overlay.advanceGraphResyncFloor(rootEpoch: rootEpoch)
                        shouldPull = true
                    }
                case let .resync(_, generation):
                    await graph.observe(generation: generation)
                    let applyStarted = DispatchTime.now().uptimeNanoseconds
                    let disposition = await graph.apply(changes)
                    switch disposition {
                    case let .committed(_, _, _, _, resync):
                        await settleGraphFlushWaiters(rootEpoch: rootEpoch, graph: graph)
                        shouldPull = true
                        if resync {
                            await scheduleFollowingWatcherReconciliationIfNeeded(
                                rootEpoch: rootEpoch,
                                graph: graph
                            )
                        }
                        if await graph.incrementalAccounting().coverage?.isComplete != true {
                            let finished = DispatchTime.now().uptimeNanoseconds
                            await pauseGraphPull(
                                rootEpoch: rootEpoch,
                                applyNanoseconds: finished >= applyStarted ? finished - applyStarted : 0
                            )
                        }
                    case .unchanged:
                        shouldPull = true
                    case .cancelled, .revoked:
                        return
                    case .rejected:
                        let accounting = await graph.incrementalAccounting()
                        if accounting.reconciling {
                            _ = await graph.recordWatcherGapReconciliationFailure()
                        } else {
                            await graph.shutdown(reason: .accountingOverflow)
                        }
                        return
                    }
                }
                if shouldPull { continue }
            }
            guard let notification = await iterator.next() else {
                if !Task.isCancelled {
                    await revokeGraphAfterOverlayTermination(
                        rootEpoch: rootEpoch,
                        graph: graph,
                        reason: .rootUnloaded
                    )
                }
                return
            }
            switch notification {
            case .changed:
                shouldPull = true
            case let .revoked(reason):
                await revokeGraphAfterOverlayTermination(
                    rootEpoch: rootEpoch,
                    graph: graph,
                    reason: reason
                )
                return
            }
        }
    }

    /// Pauses the pull loop through the injected policy. The pause ends early when a flush is
    /// requested for the root or the pull task is cancelled, so it can delay coalescing only.
    func pauseGraphPull(rootEpoch: WorkspaceCodemapRootEpoch, applyNanoseconds: UInt64) async {
        guard graphFlushWaiters[rootEpoch]?.isEmpty ?? true, !Task.isCancelled else { return }
        let pauseID = UUID()
        let policy = graphPullPause
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                let timer = Task {
                    await policy.pause(applyNanoseconds)
                    self.endGraphPullPause(rootEpoch: rootEpoch, id: pauseID)
                }
                graphPullPauses[rootEpoch] = GraphPullPauseState(
                    id: pauseID,
                    continuation: continuation,
                    timer: timer
                )
            }
        } onCancel: {
            Task { await self.endGraphPullPause(rootEpoch: rootEpoch, id: pauseID) }
        }
    }

    func endGraphPullPause(rootEpoch: WorkspaceCodemapRootEpoch, id: UUID? = nil) {
        guard let state = graphPullPauses[rootEpoch], id == nil || state.id == id else { return }
        graphPullPauses.removeValue(forKey: rootEpoch)
        state.timer.cancel()
        state.continuation.resume()
    }

    /// Waits until the root's selection graph has applied at least the overlay's current
    /// contribution generation. Returns false if the graph or its pull loop went away first.
    func flushSelectionGraph(rootEpoch: WorkspaceCodemapRootEpoch) async -> Bool {
        guard let graph = selectionGraphsByRootEpoch[rootEpoch],
              graphPullTasksByRootEpoch[rootEpoch] != nil,
              let target = await overlay.graphContributionGeneration(rootEpoch: rootEpoch)
        else { return false }
        if await graph.incrementalAccounting().appliedGeneration >= target { return true }
        guard graphPullTasksByRootEpoch[rootEpoch] != nil else { return false }
        return await withCheckedContinuation { continuation in
            graphFlushWaiters[rootEpoch, default: []].append(
                GraphFlushWaiter(target: target, continuation: continuation)
            )
            // Wake a paused loop now, and a loop idle on notifications through a fresh wakeup;
            // either way it pulls and settles this waiter after the flush was registered.
            endGraphPullPause(rootEpoch: rootEpoch)
            let overlay = overlay
            Task { await overlay.requestGraphChangeNotification(rootEpoch: rootEpoch) }
        }
    }

    func settleGraphFlushWaiters(
        rootEpoch: WorkspaceCodemapRootEpoch,
        graph: WorkspaceCodemapSelectionGraph
    ) async {
        guard graphFlushWaiters[rootEpoch]?.isEmpty == false else { return }
        let applied = await graph.incrementalAccounting().appliedGeneration
        guard let waiters = graphFlushWaiters[rootEpoch] else { return }
        let settled = waiters.filter { $0.target <= applied }
        let remaining = waiters.filter { $0.target > applied }
        graphFlushWaiters[rootEpoch] = remaining.isEmpty ? nil : remaining
        for waiter in settled {
            waiter.continuation.resume(returning: true)
        }
    }

    func abandonGraphFlushWaiters(rootEpoch: WorkspaceCodemapRootEpoch) {
        endGraphPullPause(rootEpoch: rootEpoch)
        for waiter in graphFlushWaiters.removeValue(forKey: rootEpoch) ?? [] {
            waiter.continuation.resume(returning: false)
        }
    }

    func revokeGraphAfterOverlayTermination(
        rootEpoch: WorkspaceCodemapRootEpoch,
        graph: WorkspaceCodemapSelectionGraph,
        reason: WorkspaceCodemapGraphRevocationReason
    ) async {
        await graph.shutdown(reason: reason)
        if let draining = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled) {
            await draining.value
        }
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)
    }

    func scheduleFollowingWatcherReconciliationIfNeeded(
        rootEpoch: WorkspaceCodemapRootEpoch,
        graph: WorkspaceCodemapSelectionGraph
    ) async {
        let accounting = await graph.incrementalAccounting()
        guard accounting.reconciling,
              case var .eligible(session)? = roots[rootEpoch],
              session.invalidationGeneration < UInt64.max
        else { return }
        _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)
        session.invalidationGeneration += 1
        roots[rootEpoch] = .eligible(session)
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)
        guard await overlay.beginGraphReconciliation(rootEpoch: rootEpoch) else {
            _ = await graph.recordWatcherGapReconciliationFailure()
            return
        }
        let launch = scheduleGraphIndex(rootEpoch: rootEpoch)
        if launch != .handedOff {
            _ = await graph.recordWatcherGapReconciliationFailure()
        }
    }

    func graphReconciliationDidExpire(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async {
        guard selectionGraphsByRootEpoch[rootEpoch] != nil else { return }
        if let draining = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled) {
            await draining.value
        }
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)
    }

    func graphPullLoopDidFinish(
        rootEpoch: WorkspaceCodemapRootEpoch,
        taskID: UUID
    ) {
        guard graphPullTasksByRootEpoch[rootEpoch]?.id == taskID else { return }
        abandonGraphFlushWaiters(rootEpoch: rootEpoch)
        graphPullTasksByRootEpoch.removeValue(forKey: rootEpoch)
    }

    func shutdownGraphRoot(
        rootEpoch: WorkspaceCodemapRootEpoch,
        reason: WorkspaceCodemapGraphRevocationReason
    ) async {
        await shutdownDetachedGraphRoot(detachGraphRoot(rootEpoch: rootEpoch), reason: reason)
    }

    /// Removes the epoch's graph and pull task without suspending.
    ///
    /// Callers that must survive their own awaits detach here first and shut the captured pair down
    /// afterwards, so a replacement registered for the same epoch while they were suspended cannot
    /// have its graph removed by an epoch lookup that no longer describes them.
    func detachGraphRoot(rootEpoch: WorkspaceCodemapRootEpoch) -> DetachedGraphRoot {
        // Settle the old epoch's waiters before any shutdown await can admit a replacement.
        abandonGraphFlushWaiters(rootEpoch: rootEpoch)
        return DetachedGraphRoot(
            graph: selectionGraphsByRootEpoch.removeValue(forKey: rootEpoch),
            pull: graphPullTasksByRootEpoch.removeValue(forKey: rootEpoch)
        )
    }

    func shutdownDetachedGraphRoot(
        _ detached: DetachedGraphRoot,
        reason: WorkspaceCodemapGraphRevocationReason
    ) async {
        // Revoke first so a detached candidate observes cooperative cancellation. Only then drain
        // the pull task; waiting for the pull before revocation can deadlock root replacement on a
        // large candidate build.
        if let graph = detached.graph {
            await graph.shutdown(reason: reason)
        }
        if let pull = detached.pull {
            pull.task.cancel()
            await pull.task.value
        }
    }

    #if DEBUG
        func graphPullTaskCountForTesting() -> Int {
            graphPullTasksByRootEpoch.count
        }

        /// Root capability bookkeeping, so a scenario can observe that unload terminalized the
        /// epoch instead of leaving an active record behind.
        func capabilitySnapshotForTesting() async -> WorkspaceCodemapRootCapabilityService.Snapshot {
            await capabilityService.snapshotForTesting()
        }
    #endif

    /// Hands an already-public, Git-eligible root to the graph indexer.
    ///
    /// Root readiness scheduling remains owned by `WorkspaceFileContextStore`; this method is
    /// deliberately idempotent and never performs catalog, manifest, CAS, or source work inline.
    @discardableResult
    func scheduleGraphIndex(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapGraphIndexLaunchPhase {
        guard !manifestPublicationDisabled, !isShuttingDown else { return .cancelled }
        guard case let .eligible(session)? = roots[rootEpoch] else { return .superseded }
        if let existing = graphIndexJobs[rootEpoch] {
            guard graphIndexJobIsCurrent(existing) else {
                _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .superseded)
                return scheduleGraphIndex(rootEpoch: rootEpoch)
            }
            switch existing.phase {
            case .complete:
                return .handedOff
            case .budgetLimited, .retryExhausted:
                return .handedOff
            case .cancelled, .superseded:
                _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: existing.phase)
                return scheduleGraphIndex(rootEpoch: rootEpoch)
            case .scheduled, .waitingForAdmission, .readingCatalogPage, .loadingEnvelopes,
                 .classifyingBatch, .resolvingArtifacts, .stagingManifestCache,
                 .publishingGraphChanges, .checkpointed, .persistingManifestCache, .suspendedBusy:
                guard existing.task == nil,
                      !existing.workerRecoveryExhausted,
                      existing.workerRecoveryCount < policy.maximumGraphIndexWorkerRecoveryCount
                else { return .handedOff }
                return startGraphIndexWorker(
                    jobID: existing.id,
                    rootEpoch: rootEpoch,
                    recoveryReason: existing.lastWorkerCompletionReason ?? .admissionUnavailable
                ) ? .handedOff : .superseded
            }
        }

        let jobID = UUID()
        let scheduledUptimeNanoseconds = uptimeNanoseconds()
        graphIndexJobs[rootEpoch] = GraphIndexJob(
            id: jobID,
            rootEpoch: rootEpoch,
            sessionID: session.id,
            sessionGeneration: session.generation,
            invalidationGeneration: session.invalidationGeneration,
            rootAuthority: session.capability.rootAuthority,
            catalogGeneration: session.registration.catalogGeneration,
            ingressGeneration: session.registration.ingressGeneration,
            phase: .scheduled,
            generation: nil,
            cursor: nil,
            lastProcessedCursor: nil,
            progress: .notStarted,
            inBatchProgress: nil,
            pageStartProcessedCandidateBaseline: nil,
            nextGraphChangeSequence: 0,
            pipelineScopes: [:],
            resources: .zero,
            pendingManifestMutationCount: 0,
            manifestStages: [:],
            manifestStagedByteCount: 0,
            manifestSealState: .collecting,
            retryAttempt: 0,
            retryCatalogToken: nil,
            retryCheckpointCandidateCount: 0,
            retry: nil,
            lastFailure: nil,
            budget: nil,
            checkpoint: nil,
            workerID: nil,
            task: nil,
            workerRecoveryCount: 0,
            workerRecoveryExhausted: false,
            lastWorkerCompletionReason: nil,
            workerRestartRequestedReason: nil,
            isPriorityPromoted: false,
            isQueuedForAdmission: false,
            isActiveBatch: false,
            scheduledUptimeNanoseconds: scheduledUptimeNanoseconds,
            admissionWaitStartUptimeNanoseconds: nil,
            admittedUptimeNanoseconds: nil,
            phaseEnteredUptimeNanoseconds: scheduledUptimeNanoseconds,
            lastProgressUptimeNanoseconds: scheduledUptimeNanoseconds,
            workerFinishedUptimeNanoseconds: nil,
            lastProjectedSupportedCandidateTotal: nil,
            manifestMeasurements: WorkspaceCodemapManifestMeasurementAggregate()
        )
        incrementCounter(\.graphIndexRunsScheduled)
        emit(.graphIndexRunScheduled, rootEpoch: rootEpoch, graphIndexPhase: .scheduled)
        return startGraphIndexWorker(
            jobID: jobID,
            rootEpoch: rootEpoch,
            recoveryReason: nil
        ) ? .handedOff : .superseded
    }

    func startGraphIndexWorker(
        jobID: UUID,
        rootEpoch: WorkspaceCodemapRootEpoch,
        recoveryReason: WorkspaceCodemapGraphIndexWorkerCompletionReason?
    ) -> Bool {
        guard !manifestPublicationDisabled else { return false }
        guard var job = graphIndexJobs[rootEpoch],
              job.id == jobID,
              job.task == nil,
              !job.workerRecoveryExhausted,
              graphIndexJobIsCurrent(job)
        else { return false }
        guard recoveryReason == nil ||
            job.workerRecoveryCount < policy.maximumGraphIndexWorkerRecoveryCount
        else { return false }
        let workerID = UUID()
        job.workerID = workerID
        job.workerFinishedUptimeNanoseconds = nil
        job.workerRestartRequestedReason = nil
        if recoveryReason != nil {
            job.workerRecoveryCount = addingSaturating(job.workerRecoveryCount, 1)
        }
        graphIndexJobs[rootEpoch] = job
        let task = Task(priority: .utility) {
            await self.runGraphIndex(
                jobID: jobID,
                workerID: workerID,
                rootEpoch: rootEpoch
            )
        }
        guard var installed = graphIndexJobs[rootEpoch],
              installed.id == jobID,
              installed.workerID == workerID,
              installed.task == nil
        else {
            task.cancel()
            return false
        }
        installed.task = task
        graphIndexJobs[rootEpoch] = installed
        armGraphIndexWatchdog(jobID: jobID, workerID: workerID, rootEpoch: rootEpoch)
        return true
    }

    @discardableResult
    func prioritizeGraphIndexNow(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapGraphIndexPrioritizeDisposition {
        guard !isShuttingDown,
              case .eligible? = roots[rootEpoch]
        else { return .unavailable }
        guard var job = graphIndexJobs[rootEpoch] else {
            return scheduleGraphIndex(rootEpoch: rootEpoch) == .handedOff ? .scheduled : .unavailable
        }
        guard graphIndexJobIsCurrent(job) else {
            _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .superseded)
            return scheduleGraphIndex(rootEpoch: rootEpoch) == .handedOff ? .scheduled : .unavailable
        }
        switch job.phase {
        case .complete:
            guard !graphIndexExclusions(rootEpoch: rootEpoch).isEmpty else { return .alreadyComplete }
            // A recheck already using this job must finish with its own reservations intact.
            if graphIndexSlowRetries[rootEpoch]?.isRechecking == true { return .promoted }
            if job.task == nil {
                recheckGraphIndexExclusionsNow(job)
            } else {
                graphIndexJobs[rootEpoch]?.wantsImmediateExclusionRecheck = true
            }
            return .scheduled
        case .cancelled, .superseded, .retryExhausted:
            // The whole root is indexed again, so every excluded file gets a fresh start with it.
            graphIndexFileFaults.removeValue(forKey: rootEpoch)
            _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: job.phase)
            return scheduleGraphIndex(rootEpoch: rootEpoch) == .handedOff ? .scheduled : .unavailable
        case .budgetLimited:
            return .unavailable
        case .scheduled, .waitingForAdmission, .readingCatalogPage, .loadingEnvelopes,
             .classifyingBatch, .resolvingArtifacts, .stagingManifestCache,
             .publishingGraphChanges, .checkpointed, .persistingManifestCache, .suspendedBusy:
            break
        }
        let workerRecoveryLimitReached =
            job.workerRecoveryCount >= policy.maximumGraphIndexWorkerRecoveryCount
        if job.task == nil,
           job.workerRecoveryExhausted || workerRecoveryLimitReached
        {
            job.workerRecoveryExhausted = false
            job.workerRecoveryCount = 0
        } else if job.workerRecoveryExhausted {
            return .unavailable
        }
        prioritizedGraphIndexRootEpoch = rootEpoch
        job.isPriorityPromoted = true
        if !graphIndexExclusions(rootEpoch: rootEpoch).isEmpty {
            job.wantsImmediateExclusionRecheck = true
        }
        job.retryAttempt = 0
        job.retry = nil
        job.lastFailure = nil
        job.isSlowRetrying = false
        job.slowRetryAttempt = 0
        graphIndexJobs[rootEpoch] = job
        publishGraphIndexExecutionState(rootEpoch: rootEpoch)
        #if DEBUG
            recordGraphIndexDebugEvent(
                kind: .graphIndexRunScheduled,
                rootEpoch: rootEpoch,
                jobID: job.id,
                phase: job.phase,
                reason: .prioritizeRestart
            )
        #endif
        guard job.task != nil else {
            return startGraphIndexWorker(
                jobID: job.id,
                rootEpoch: rootEpoch,
                recoveryReason: .prioritizeRestart
            ) ? .restarted : .unavailable
        }
        if job.phase == .suspendedBusy {
            requestGraphIndexWorkerRestart(
                jobID: job.id,
                rootEpoch: rootEpoch,
                reason: .prioritizeRestart
            )
            return .restarted
        }
        scheduleGraphIndexAdmissions()
        return .promoted
    }

    func cancelGraphIndex(rootEpoch: WorkspaceCodemapRootEpoch) {
        _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)
    }

    func demand(_ demand: WorkspaceCodemapBindingDemand) async -> WorkspaceCodemapBindingDemandResult {
        let requestID = UUID()
        let cancellation = DemandCancellationState()
        return await withTaskCancellationHandler {
            if Task.isCancelled || cancellation.isCancelled {
                return .cancelled
            }
            return await withCheckedContinuation { continuation in
                admitOrQueue(
                    requestID: requestID,
                    demand: demand,
                    cancellation: cancellation,
                    continuation: continuation
                )
            }
        } onCancel: {
            cancellation.cancel()
            Task {
                if await self.cancelRequest(requestID: requestID) {
                    await self.recordCancellationTelemetry(1)
                }
            }
        }
    }

    /// Resolves an already-published clean Git artifact without demand admission, manifest
    /// adoption, source classification, source-authority capture, or worktree materialization.
    /// Targeted invalidation removes the path graphIndex or changes its generation, so the
    /// durable record remains authoritative only while the captured path identity is current.
    func lookupPublishedArtifact(
        _ request: WorkspaceCodemapPublishedArtifactLookupRequest
    ) async -> WorkspaceCodemapPublishedArtifactLookupResult {
        guard !Task.isCancelled else { return .cancelled }
        let contextResult = publishedArtifactLookupContext(request)
        let context: PublishedArtifactLookupContext
        switch contextResult {
        case let .success(value):
            context = value
        case let .failure(reason):
            recordPublishedArtifactLookupMiss(request: request, reason: reason)
            return .miss(reason)
        }

        let resolution: CodeMapArtifactCoordinatorResolution
        let source: WorkspaceCodemapPublishedArtifactLookupSource
        do {
            switch try await runtime.coordinator.resolve(CodeMapArtifactBuildRequest(
                ownerID: request.ownerID,
                priority: .demand,
                target: .artifactKey(context.record.artifactKey)
            )) {
            case let .ready(value):
                resolution = value
                source = .graphIndexCAS
            case .miss:
                switch try await runtime.coordinator.resolve(CodeMapArtifactBuildRequest(
                    ownerID: request.ownerID,
                    priority: .demand,
                    target: .locator(context.record.locatorIdentity)
                )) {
                case let .ready(value):
                    guard value.handle.key == context.record.artifactKey else {
                        recordPublishedArtifactLookupMiss(request: request, reason: .currentnessMismatch)
                        return .miss(.currentnessMismatch)
                    }
                    resolution = value
                    source = .locatorCAS
                case .miss:
                    recordPublishedArtifactLookupMiss(request: request, reason: .artifactMissing)
                    return .miss(.artifactMissing)
                }
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            recordPublishedArtifactLookupMiss(request: request, reason: .artifactMissing)
            return .miss(.artifactMissing)
        }

        guard !Task.isCancelled else { return .cancelled }
        #if DEBUG
            await hooks.afterPublishedArtifactLookupBeforeCurrentnessValidation(context.rootEpoch)
        #endif
        guard publishedArtifactLookupIsCurrent(context, request: request),
              (try? VerifiedGitBlobCodeMapLocatorAssociation.revalidatePersisted(
                  identity: context.record.locatorIdentity,
                  artifactKey: context.record.artifactKey,
                  casHandle: resolution.handle
              )) != nil,
              publishedArtifactOutcomeMatches(
                  resolution.handle.outcome,
                  manifestOutcome: context.record.outcome
              )
        else {
            #if DEBUG
                incrementCounter(\.publishedArtifactPostLookupCurrentnessRejections)
                emit(
                    .publishedArtifactPostLookupCurrentnessRejection,
                    rootEpoch: context.rootEpoch,
                    artifact: resolution.handle.key,
                    publishedArtifactLookupSource: source
                )
            #endif
            recordPublishedArtifactLookupMiss(request: request, reason: .currentnessMismatch)
            return .miss(.currentnessMismatch)
        }

        switch source {
        case .graphIndexCAS:
            incrementCounter(\.publishedArtifactGraphIndexCASHits)
        case .locatorCAS:
            incrementCounter(\.publishedArtifactLocatorCASHits)
        }
        emit(
            .publishedArtifactLookupHit,
            rootEpoch: context.rootEpoch,
            artifact: resolution.handle.key,
            publishedArtifactLookupSource: source
        )
        return .hit(WorkspaceCodemapPublishedArtifactLookupHit(
            handle: resolution.handle,
            source: source
        ))
    }

    @discardableResult
    func cancel(owner: WorkspaceCodemapLiveDemandOwner) async -> Int {
        let requestIDs = queuedRequests.values
            .filter { $0.demand.owner == owner }
            .map(\.id) + activeRequests.values.filter { $0.publicOwner == owner }.map(\.id)
        let cancellationBatch = synchronouslyCancelRequests(requestIDs)
        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)
        recordCancellationTelemetry(cancellationBatch.cancelledRequestCount)
        return cancellationBatch.cancelledRequestCount
    }

    @discardableResult
    func cancelRequest(requestID: UUID) async -> Bool {
        let cancellationBatch = synchronouslyCancelRequests([requestID])
        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)
        return cancellationBatch.cancelledRequestCount == 1
    }

    func invalidateModified(
        rootEpoch: WorkspaceCodemapRootEpoch,
        standardizedRelativePaths: Set<String>
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        await invalidatePaths(rootEpoch, paths: standardizedRelativePaths, reason: .modified)
    }

    func invalidateDeleted(
        rootEpoch: WorkspaceCodemapRootEpoch,
        standardizedRelativePaths: Set<String>
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        await invalidatePaths(rootEpoch, paths: standardizedRelativePaths, reason: .deleted)
    }

    func invalidateRenamed(
        rootEpoch: WorkspaceCodemapRootEpoch,
        from oldPath: String,
        to newPath: String
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        await invalidatePaths(rootEpoch, paths: [oldPath, newPath], reason: .renamed)
    }

    func invalidateWatcherGap(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        guard case var .eligible(session)? = roots[rootEpoch],
              session.invalidationGeneration < UInt64.max,
              let graph = selectionGraphsByRootEpoch[rootEpoch]
        else {
            return await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .watcherGap)
        }
        let reconciliation = await graph.beginWatcherGapReconciliation()
        if case .coalesced = reconciliation {
            _ = await overlay.beginGraphReconciliation(rootEpoch: rootEpoch)
            emit(.invalidation, rootEpoch: rootEpoch, invalidationReason: .watcherGap)
            return WorkspaceCodemapBindingInvalidationResult(
                revokedOverlayCount: 0,
                cancelledRequestCount: 0,
                manifestWriteFailed: false
            )
        }
        if case .revoked = reconciliation {
            return await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .watcherGap)
        }

        _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)
        session.invalidationGeneration += 1
        roots[rootEpoch] = .eligible(session)
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)

        let requestIDs = activeRequests.values.filter { $0.rootEpoch == rootEpoch }.map(\.id)
        let queuedIDs = queuedRequests.values.filter { $0.rootEpoch == rootEpoch }.map(\.id)
        let cancellationBatch = synchronouslyCancelRequests(requestIDs + queuedIDs)
        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)

        guard await overlay.beginGraphReconciliation(rootEpoch: rootEpoch),
              scheduleGraphIndex(rootEpoch: rootEpoch) == .handedOff
        else {
            _ = await graph.recordWatcherGapReconciliationFailure()
            return await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .watcherGap)
        }
        recordCancellationTelemetry(cancellationBatch.cancelledRequestCount)
        emit(.invalidation, rootEpoch: rootEpoch, invalidationReason: .watcherGap)
        return WorkspaceCodemapBindingInvalidationResult(
            revokedOverlayCount: 0,
            cancelledRequestCount: cancellationBatch.cancelledRequestCount,
            manifestWriteFailed: false
        )
    }

    func invalidateCheckout(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .checkoutChanged)
    }

    func invalidateCatalog(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .catalogChanged)
    }

    func invalidateRepositoryAuthority(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) async -> WorkspaceCodemapBindingInvalidationResult {
        await invalidateRootAuthority(rootEpoch: rootEpoch, reason: .authorityChanged)
    }

    func unloadRoot(rootEpoch: WorkspaceCodemapRootEpoch) async {
        #if DEBUG
            defer {
                debugManifestFailureCountsByRootEpoch.removeValue(forKey: rootEpoch)
                debugLastManifestFailureByRootEpoch.removeValue(forKey: rootEpoch)
                debugManifestMeasurementsByRootEpoch.removeValue(forKey: rootEpoch)
            }
        #endif
        if case .registering? = roots[rootEpoch] {
            roots.removeValue(forKey: rootEpoch)
            pruneAdmissionHistory()
            await capabilityService.release(rootEpoch: rootEpoch)
            await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
            _ = await overlay.unregister(rootEpoch: rootEpoch)
            emit(.rootUnload, rootEpoch: rootEpoch)
            return
        }
        let manifestWriterSession: CodeMapRootManifestWriterSessionToken? = if case let .eligible(session)? =
            roots[rootEpoch]
        {
            session.manifest.writerSession
        } else {
            nil
        }
        let requestIDs = queuedRequests.values.filter { $0.rootEpoch == rootEpoch }.map(\.id) +
            activeRequests.values.filter { $0.rootEpoch == rootEpoch }.map(\.id)
        _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)
        let graphIndexTasks = drainingGraphIndexTasks.compactMap { jobID, task in
            drainingGraphIndexRootEpochs[jobID] == rootEpoch ? task : nil
        }
        graphIndexFileFaults.removeValue(forKey: rootEpoch)
        roots.removeValue(forKey: rootEpoch)
        detachManifestWriters(rootEpoch: rootEpoch)
        detachManifestAdoptionOperations(rootEpoch: rootEpoch)
        let cancellationBatch = synchronouslyCancelRequests(requestIDs)
        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)
        await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
        _ = await overlay.unregister(rootEpoch: rootEpoch)
        adoptionReservations = adoptionReservations.filter { $0.key.rootEpoch != rootEpoch }
        retainedAdoptions = retainedAdoptions.filter { $0.key.rootEpoch != rootEpoch }
        pruneAdmissionHistory()
        recordCancellationTelemetry(cancellationBatch.cancelledRequestCount)
        for task in graphIndexTasks {
            await task.value
        }
        if let manifestWriterSession {
            await runtime.manifestStore.endManifestWriterSession(manifestWriterSession)
        }
        await capabilityService.release(rootEpoch: rootEpoch)
        emit(.rootUnload, rootEpoch: rootEpoch)
    }

    func shutdown() async {
        if shutdownComplete {
            return
        }
        if isShuttingDown {
            await waitForShutdownCompletion()
            return
        }

        isShuttingDown = true
        #if DEBUG
            for hold in debugGraphIndexAdmissionHolds.values {
                hold.expiryTask.cancel()
            }
            debugGraphIndexAdmissionHolds.removeAll()
            debugGraphIndexAdmissionEnqueuedAtNanoseconds.removeAll()
            debugManifestFailureCountsByRootEpoch.removeAll()
            debugLastManifestFailureByRootEpoch.removeAll()
            debugManifestMeasurementsByRootEpoch.removeAll()
        #endif
        let rootEpochs = Array(roots.keys)
        for rootEpoch in rootEpochs {
            _ = cancelGraphIndexJob(rootEpoch: rootEpoch, terminalPhase: .cancelled)
        }
        let graphIndexTasks = Array(drainingGraphIndexTasks.values)
        let manifestWriterSessions = roots.values.compactMap { record -> CodeMapRootManifestWriterSessionToken? in
            guard case let .eligible(session) = record else { return nil }
            return session.manifest.writerSession
        }
        let requestIDs = Array(queuedRequests.keys) + Array(activeRequests.keys)
        graphIndexFileFaults.removeAll()
        roots.removeAll()
        let writerTasks = cancelAllManifestWriters()
        let cancellationBatch = synchronouslyCancelRequests(requestIDs)
        adoptionReservations.removeAll()
        retainedAdoptions.removeAll()
        let adoptionOperations = Array(manifestAdoptionOperations.values)
        manifestAdoptionOperations.removeAll()
        for operation in adoptionOperations {
            operation.task.cancel()
            drainingManifestAdoptionTasks[operation.attempt.operationID] = operation.task
            for waiter in operation.waiters.values {
                waiter.resume()
            }
        }
        let adoptionTasks = Array(drainingManifestAdoptionTasks.values)
        rootLastAdmission.removeAll()
        ownerLastAdmission.removeAll()
        consecutiveDemandAdmissions = 0
        recordCancellationTelemetry(cancellationBatch.cancelledRequestCount)
        let requestTasks = Array(drainingRequestTasks.values)

        await cancelOverlayAssociations(cancellationBatch.overlayCancellations)
        for rootEpoch in rootEpochs {
            await shutdownGraphRoot(rootEpoch: rootEpoch, reason: .rootUnloaded)
            _ = await overlay.unregister(rootEpoch: rootEpoch)
        }
        for task in requestTasks {
            await task.value
        }
        for task in writerTasks {
            await task.value
        }
        for task in adoptionTasks {
            _ = await task.value
        }
        for task in graphIndexTasks {
            await task.value
        }
        for writerSession in manifestWriterSessions {
            await runtime.manifestStore.endManifestWriterSession(writerSession)
        }
        for rootEpoch in rootEpochs {
            await capabilityService.release(rootEpoch: rootEpoch)
        }
        await waitForRegistrationOperationsToDrain()
        await capabilityService.drain()

        adoptionReservations.removeAll()
        retainedAdoptions.removeAll()
        drainingManifestAdoptionTasks.removeAll()
        drainingRequestTasks.removeAll()
        for task in graphIndexWatchdogTasks.values {
            task.cancel()
        }
        graphIndexWatchdogTasks.removeAll()
        prioritizedGraphIndexRootEpoch = nil
        drainingGraphIndexTasks.removeAll()
        drainingGraphIndexResources.removeAll()
        drainingGraphIndexRootEpochs.removeAll()
        graphIndexAdmissionQueue.removeAll()
        activeGraphIndexJobIDs.removeAll()
        graphIndexRootLastAdmission.removeAll()
        pruneAdmissionHistory()
        shutdownComplete = true
        let waiters = shutdownWaiters
        shutdownWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Snapshot, freeze and cached-ready access are serving boundaries: consuming a graph or a
    /// frozen result still requires validating that the root binding is current.
    ///
    /// The overlay await is itself a suspension point, so each result is checked against the
    /// authority that was validated; a value produced for a replacement authority is not the one
    /// this caller asked for.
    func snapshot(rootEpoch: WorkspaceCodemapRootEpoch) async -> WorkspaceCodemapLiveRootSnapshot? {
        guard let expectation = await validatedRootAuthority(rootEpoch: rootEpoch),
              let snapshot = await overlay.snapshot(rootEpoch: rootEpoch),
              snapshot.rootAuthority == expectation.rootAuthority,
              sessionIsCurrent(expectation, rootEpoch: rootEpoch)
        else { return nil }
        return snapshot
    }

    func freeze(rootEpoch: WorkspaceCodemapRootEpoch) async -> WorkspaceCodemapLiveOverlayBundle? {
        guard let expectation = await validatedRootAuthority(rootEpoch: rootEpoch),
              let bundle = await overlay.freeze(rootEpoch: rootEpoch)
        else { return nil }
        guard servedBundleIsCurrent(bundle, expectation: expectation, rootEpoch: rootEpoch) else {
            bundle.close()
            return nil
        }
        return bundle
    }

    func freezeReadyArtifact(
        rootEpoch: WorkspaceCodemapRootEpoch,
        fileID: UUID,
        requestGeneration: UInt64
    ) async -> WorkspaceCodemapLiveOverlayBundle? {
        guard let expectation = await validatedRootAuthority(rootEpoch: rootEpoch),
              let bundle = await overlay.freezeReadyArtifact(
                  rootEpoch: rootEpoch,
                  fileID: fileID,
                  requestGeneration: requestGeneration
              )
        else { return nil }
        guard servedBundleIsCurrent(bundle, expectation: expectation, rootEpoch: rootEpoch) else {
            bundle.close()
            return nil
        }
        return bundle
    }

    /// The overlay await is a suspension point of its own: the validated session may have been
    /// revoked while it ran, and its result still carries the matching authority token. Serving
    /// therefore requires both the token and the session that was validated to still be installed.
    func servedBundleIsCurrent(
        _ bundle: WorkspaceCodemapLiveOverlayBundle,
        expectation: SessionAuthorityExpectation,
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> Bool {
        bundle.rootAuthority == expectation.rootAuthority &&
            sessionIsCurrent(expectation, rootEpoch: rootEpoch)
    }

    @discardableResult
    func revokeReadyArtifact(
        rootEpoch: WorkspaceCodemapRootEpoch,
        fileID: UUID,
        requestGeneration: UInt64
    ) async -> Bool {
        await overlay.revokeReadyArtifact(
            rootEpoch: rootEpoch,
            fileID: fileID,
            requestGeneration: requestGeneration
        )
    }

    func graphIndexExecutionUpdates(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> AsyncStream<WorkspaceCodemapGraphIndexExecutionReport> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            graphIndexExecutionContinuations[id] = (rootEpoch, continuation)
            continuation.yield(graphIndexExecutionReport(rootEpoch: rootEpoch))
            continuation.onTermination = { _ in
                Task { await self.removeGraphIndexExecutionContinuation(id) }
            }
        }
    }

    func graphIndexExecutionState(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapGraphIndexExecutionState {
        guard let job = graphIndexJobs[rootEpoch] else { return .available }
        if job.phase == .budgetLimited, let budget = job.budget {
            return .budgetLimited(budget)
        }
        if job.phase == .retryExhausted || job.isSlowRetrying { return .retryExhausted }
        return job.workerRecoveryExhausted ? .exhausted : .available
    }

    func graphIndexExecutionReport(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapGraphIndexExecutionReport {
        let state = graphIndexExecutionState(rootEpoch: rootEpoch)
        return WorkspaceCodemapGraphIndexExecutionReport(
            state: state,
            failure: state == .retryExhausted ? graphIndexJobs[rootEpoch]?.lastFailure : nil,
            exclusions: graphIndexExclusions(rootEpoch: rootEpoch),
            nextRetryUptimeNanoseconds: graphIndexSlowRetries[rootEpoch]?.nextUptimeNanoseconds
        )
    }

    func publishGraphIndexExecutionState(rootEpoch: WorkspaceCodemapRootEpoch) {
        let report = graphIndexExecutionReport(rootEpoch: rootEpoch)
        for entry in graphIndexExecutionContinuations.values where entry.rootEpoch == rootEpoch {
            entry.continuation.yield(report)
        }
    }

    func removeGraphIndexExecutionContinuation(_ id: UUID) {
        graphIndexExecutionContinuations.removeValue(forKey: id)
    }

    func accounting() -> WorkspaceCodemapBindingEngineAccounting {
        var eligible = 0
        var unavailable = 0
        var active = 0
        var owners = Set<WorkspaceCodemapLiveDemandOwner>()
        var dirty = 0
        for record in roots.values {
            switch record {
            case .registering:
                continue
            case .unavailable:
                unavailable += 1
            case let .eligible(session):
                eligible += 1
                dirty += session.pipelines.values.count(where: {
                    $0.git?.manifestState == .dirtyRetryRequired
                })
            }
        }
        active = activeRequests.count
        owners.formUnion(activeRequests.values.map(\.publicOwner))
        owners.formUnion(queuedRequests.values.map(\.demand.owner))
        let reservedSourceBytes = activeRequests.values.reduce(UInt64(0)) {
            addingSaturating($0, $1.reservedSourceBytes)
        }
        let adoptionUsage = adoptionLeaseUsage()
        let orderedGraphIndexAdmissionQueue = graphIndexAdmissionQueue.sorted { left, right in
            let leftAdmission = graphIndexRootLastAdmission[left.rootEpoch] ?? 0
            let rightAdmission = graphIndexRootLastAdmission[right.rootEpoch] ?? 0
            if leftAdmission != rightAdmission { return leftAdmission < rightAdmission }
            if left.enqueueOrdinal != right.enqueueOrdinal {
                return left.enqueueOrdinal < right.enqueueOrdinal
            }
            return rootEpochPrecedes(left.rootEpoch, right.rootEpoch)
        }
        let graphIndexQueuePositionByJobID = Dictionary(
            uniqueKeysWithValues:
            orderedGraphIndexAdmissionQueue.enumerated().map { index, waiter in
                (waiter.jobID, index + 1)
            }
        )
        let graphIndexRoots: [WorkspaceCodemapBindingEngineGraphIndexRootAccounting] = graphIndexJobs.values.sorted {
            rootEpochPrecedes($0.rootEpoch, $1.rootEpoch)
        }.map { job -> WorkspaceCodemapBindingEngineGraphIndexRootAccounting in
            let drainingResources = drainingGraphIndexResources.reduce(
                WorkspaceCodemapGraphIndexResourceAccounting.zero
            ) { partial, element in
                guard drainingGraphIndexRootEpochs[element.key] == job.rootEpoch else { return partial }
                switch partial.adding(element.value) {
                case let .success(value):
                    return value
                case .failure:
                    return WorkspaceCodemapGraphIndexResourceAccounting(
                        retainedPathBytes: .max,
                        retainedSourceBytes: .max,
                        retainedGraphIndexBytes: .max,
                        stagedGraphBytes: .max,
                        residentGraphBytes: .max,
                        queuedManifestMutationBytes: .max
                    )
                }
            }
            let rootResources = switch job.resources.adding(drainingResources) {
            case let .success(value): value
            case .failure:
                WorkspaceCodemapGraphIndexResourceAccounting(
                    retainedPathBytes: .max,
                    retainedSourceBytes: .max,
                    retainedGraphIndexBytes: .max,
                    stagedGraphBytes: .max,
                    residentGraphBytes: .max,
                    queuedManifestMutationBytes: .max
                )
            }
            let cursor = job.cursor ?? job.lastProcessedCursor
            #if DEBUG
                let cursorFingerprint = cursor.map(graphIndexCursorFingerprint)
            #else
                let cursorFingerprint: String? = nil
            #endif
            return WorkspaceCodemapBindingEngineGraphIndexRootAccounting(
                rootEpoch: job.rootEpoch,
                jobID: job.id,
                phase: job.phase,
                progress: job.progress,
                workerPresent: job.task != nil,
                workerRecoveryCount: job.workerRecoveryCount,
                lastWorkerCompletionReason: job.lastWorkerCompletionReason,
                isPriorityPromoted: job.isPriorityPromoted,
                isQueuedForAdmission: job.isQueuedForAdmission,
                queuePosition: graphIndexQueuePositionByJobID[job.id],
                queuedBatchCount: job.isQueuedForAdmission ? 1 : 0,
                activeBatchCount: activeGraphIndexBatchCount(rootEpoch: job.rootEpoch),
                drainingBatchCount: drainingGraphIndexRootEpochs.values.count(where: {
                    $0 == job.rootEpoch
                }),
                resources: rootResources,
                retryAttempt: job.retryAttempt,
                retry: job.retry,
                budget: job.budget,
                scheduledUptimeNanoseconds: job.scheduledUptimeNanoseconds,
                admissionWaitStartUptimeNanoseconds: job.admissionWaitStartUptimeNanoseconds,
                admittedUptimeNanoseconds: job.admittedUptimeNanoseconds,
                phaseEnteredUptimeNanoseconds: job.phaseEnteredUptimeNanoseconds,
                lastProgressUptimeNanoseconds: job.lastProgressUptimeNanoseconds,
                workerFinishedUptimeNanoseconds: job.workerFinishedUptimeNanoseconds,
                lastProjectedSupportedCandidateTotal: job.lastProjectedSupportedCandidateTotal,
                pageStartProcessedCandidateBaseline: job.pageStartProcessedCandidateBaseline,
                pageOrdinal: job.progress.catalogPageCount,
                cursorPresent: cursor != nil,
                cursorFingerprint: cursorFingerprint,
                inBatchCandidateCount: job.inBatchProgress?.candidateCount,
                inBatchResolvedCandidateCount: job.inBatchProgress?.resolvedCandidateCount,
                checkpointPresent: job.checkpoint != nil,
                manifestMeasurements: job.manifestMeasurements,
                batchTiming: job.batchTiming
            )
        }
        let liveGraphIndexResources = graphIndexJobs.values.reduce(
            WorkspaceCodemapGraphIndexResourceAccounting.zero
        ) { partial, job in
            switch partial.adding(job.resources) {
            case let .success(value): value
            case .failure:
                WorkspaceCodemapGraphIndexResourceAccounting(
                    retainedPathBytes: .max,
                    retainedSourceBytes: .max,
                    retainedGraphIndexBytes: .max,
                    stagedGraphBytes: .max,
                    residentGraphBytes: .max,
                    queuedManifestMutationBytes: .max
                )
            }
        }
        let graphIndexResources = drainingGraphIndexResources.values.reduce(
            liveGraphIndexResources
        ) { partial, resources in
            switch partial.adding(resources) {
            case let .success(value): value
            case .failure:
                WorkspaceCodemapGraphIndexResourceAccounting(
                    retainedPathBytes: .max,
                    retainedSourceBytes: .max,
                    retainedGraphIndexBytes: .max,
                    stagedGraphBytes: .max,
                    residentGraphBytes: .max,
                    queuedManifestMutationBytes: .max
                )
            }
        }
        return WorkspaceCodemapBindingEngineAccounting(
            rootCount: roots.count,
            eligibleRootCount: eligible,
            unavailableRootCount: unavailable,
            activeRequestCount: active,
            queuedRequestCount: queuedRequests.count,
            ownerCount: owners.count,
            reservedSourceByteCount: reservedSourceBytes,
            manifestAdoptionLeaseCount: adoptionUsage?.count ?? .max,
            manifestAdoptionLeaseByteCount: adoptionUsage?.bytes ?? .max,
            rootAdmissionHistoryCount: rootLastAdmission.count,
            ownerAdmissionHistoryCount: ownerLastAdmission.count,
            dirtyManifestCount: dirty,
            counters: counters,
            graphIndexJobCount: graphIndexJobs.count,
            suspendedGraphIndexJobCount: graphIndexJobs.values.count(where: {
                $0.phase == .suspendedBusy
            }),
            queuedGraphIndexBatchCount: graphIndexAdmissionQueue.count,
            activeGraphIndexBatchCount: activeGraphIndexJobIDs.count,
            drainingGraphIndexTaskCount: drainingGraphIndexTasks.count,
            graphIndexResources: graphIndexResources,
            graphIndexRoots: graphIndexRoots
        )
    }
}
