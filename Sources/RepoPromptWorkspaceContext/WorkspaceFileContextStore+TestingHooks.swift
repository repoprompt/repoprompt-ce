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
    #if DEBUG
        func setCodemapGraphIndexBuildStartHandlerForTesting(
            _ handler: (@Sendable (WorkspaceCodemapRootEpoch) async -> Void)?
        ) {
            codemapGraphIndexBuildStartHandler = handler
        }

        func setCodemapGraphIndexCatalogBuildHandlerForTesting(
            _ handler: (@Sendable (WorkspaceCodemapRootEpoch) async -> Void)?
        ) {
            codemapGraphIndexCatalogBuildHandler = handler
        }

        func codemapGraphIndexBuildStoreEventsForTesting(
            rootID: UUID? = nil
        ) -> [CodemapGraphIndexBuildStoreEvent] {
            codemapGraphIndexBuildStoreEvents.filter { event in
                rootID.map { event.rootEpoch.rootID == $0 } ?? true
            }
        }

        func debugCodemapGraphIndexStoreEvents(
            rootID: UUID? = nil,
            sinceOrdinal: UInt64?,
            limit: Int
        ) -> CodemapGraphStatusStoreEventPage {
            let rootEvents = codemapGraphIndexBuildStoreEvents.filter { event in
                rootID.map { event.rootEpoch.rootID == $0 } ?? true
            }
            let events = Array(rootEvents.lazy.filter { event in
                sinceOrdinal.map { event.ordinal > $0 } ?? true
            }.prefix(min(max(0, limit), 1024)).map { event in
                CodemapGraphStatusStoreEventSnapshot(
                    ordinal: event.ordinal,
                    rootEpoch: event.rootEpoch,
                    kind: event.kind.rawValue,
                    launchPhase: CodemapFullLoadDebugSupport.launchPhaseName(event.launchPhase),
                    uptimeNanoseconds: event.uptimeNanoseconds
                )
            })
            return CodemapGraphStatusStoreEventPage(
                firstOrdinal: rootEvents.first?.ordinal ?? 0,
                lastOrdinal: rootEvents.last?.ordinal ?? 0,
                nextOrdinal: events.last?.ordinal,
                events: events
            )
        }

        func codemapGraphIndexBuildLaunchPhaseForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> WorkspaceCodemapGraphIndexLaunchPhase? {
            codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch]?.phase
        }

        func codemapEligibilityFlightCountForTesting() -> Int {
            codemapEligibilityFlightsByRootEpoch.count
        }

        /// Counts of live per-subscriber stream continuations. A released
        /// subscriber's slot is removed via `onTermination`, so these should
        /// return to zero after the subscribing view model is released.
        func streamContinuationCountsForTesting() -> (
            appliedIndex: Int, codemapMarkerReadiness: Int, codemapRootStatus: Int
        ) {
            (
                appliedIndexContinuations.count,
                codemapMarkerReadinessContinuations.count,
                codemapRootStatusContinuations.count
            )
        }

        func codemapGraphIndexBuildRetrySnapshotForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (attempt: Int, deadlineNanoseconds: UInt64)? {
            codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch].map {
                (attempt: $0.attempt, deadlineNanoseconds: $0.deadlineNanoseconds)
            }
        }

        func codemapGraphIndexRetryExhaustionForTesting(
            rootEpoch: WorkspaceCodemapRootEpoch
        ) -> (attempt: Int, uptimeNanoseconds: UInt64)? {
            codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch].map {
                (attempt: $0.attempt, uptimeNanoseconds: $0.uptimeNanoseconds)
            }
        }

        package func debugAcquireCodemapGraphIndexAdmissionHold(
            rootID: UUID,
            expiresAfterMilliseconds: UInt64
        ) async -> (
            holdID: UUID,
            metrics: [String: UInt64],
            queueWaitMilliseconds: [UInt64]
        )? {
            guard let owner = debugCodemapBindingEngine(rootID: rootID),
                  let acquired = await owner.engine.debugAcquireGraphIndexAdmissionHold(
                      rootEpoch: owner.rootEpoch,
                      expiresAfterMilliseconds: expiresAfterMilliseconds
                  )
            else { return nil }
            debugCodemapGraphIndexHoldOwners[acquired.holdID] = owner
            debugCodemapGraphIndexHoldExpiryTasks[acquired.holdID] = Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: (expiresAfterMilliseconds + 1000) * 1_000_000
                )
                guard !Task.isCancelled else { return }
                await self?.debugForgetCodemapGraphIndexAdmissionHold(acquired.holdID)
            }
            return acquired
        }

        package func debugReleaseCodemapGraphIndexAdmissionHold(
            rootID: UUID,
            holdID: UUID
        ) async -> (
            released: Bool,
            metrics: [String: UInt64],
            queueWaitMilliseconds: [UInt64]
        )? {
            let owner: (rootEpoch: WorkspaceCodemapRootEpoch, engine: WorkspaceCodemapBindingEngine)
            if let retained = debugCodemapGraphIndexHoldOwners[holdID] {
                guard retained.rootEpoch.rootID == rootID else { return nil }
                owner = retained
            } else {
                guard let current = debugCodemapBindingEngine(rootID: rootID) else { return nil }
                owner = current
            }
            let released = await owner.engine.debugReleaseGraphIndexAdmissionHold(
                holdID,
                rootEpoch: owner.rootEpoch
            )
            debugCodemapGraphIndexHoldOwners.removeValue(forKey: holdID)
            debugCodemapGraphIndexHoldExpiryTasks.removeValue(forKey: holdID)?.cancel()
            return released
        }

        package func debugCodemapGraphIndexAdmissionSnapshot(
            rootID: UUID
        ) async -> (
            metrics: [String: UInt64],
            queueWaitMilliseconds: [UInt64]
        )? {
            guard let owner = debugCodemapBindingEngine(rootID: rootID) else { return nil }
            return await owner.engine.debugGraphIndexAdmissionSnapshot(rootEpoch: owner.rootEpoch)
        }

        struct DebugCodemapFullLoadCapture {
            let rootEpoch: WorkspaceCodemapRootEpoch
            let catalogGeneration: UInt64
            let ingressGeneration: UInt64
            let rootKind: WorkspaceRootKind
            let launchPhase: WorkspaceCodemapGraphIndexLaunchPhase?
            let terminalReason: WorkspaceCodemapRootTerminalUnavailableReason?
            let engine: WorkspaceCodemapBindingEngine?
            let milestones: [CodemapFullLoadMilestone]

            var identity: CodemapFullLoadRootIdentity {
                CodemapFullLoadRootIdentity(
                    rootEpoch: rootEpoch,
                    catalogGeneration: catalogGeneration,
                    ingressGeneration: ingressGeneration,
                    engineIdentity: engine.map(ObjectIdentifier.init)
                )
            }
        }

        struct DebugCodemapFullLoadEngineObservation {
            let graph: WorkspaceCodemapGraphIncrementalAccounting?
            let accounting: WorkspaceCodemapBindingEngineAccounting?
            let queueWaitMilliseconds: [UInt64]
            let sourceMode: WorkspaceCodemapRootSourceMode?
        }

        package func debugCodemapGraphStatusSnapshot(
            rootID: UUID? = nil,
            includeEvents: Bool = false,
            sinceStoreOrdinal: UInt64? = nil,
            sinceEngineOrdinal: UInt64? = nil,
            eventLimit: Int = 256
        ) async -> CodemapGraphStatusSnapshot {
            let captures = rootsForPathLookup(scope: .visibleWorkspace)
                .filter { root in rootID.map { $0 == root.id } ?? true }
                .sorted { $0.id.uuidString < $1.id.uuidString }
                .compactMap { root -> (
                    rootEpoch: WorkspaceCodemapRootEpoch,
                    rootKind: WorkspaceRootKind,
                    catalogGeneration: UInt64,
                    ingressGeneration: UInt64,
                    eligibilityFlightPresent: Bool,
                    launch: CodemapGraphStatusLaunchSnapshot?,
                    engine: WorkspaceCodemapBindingEngine?
                )? in
                    guard let state = rootStatesByID[root.id] else { return nil }
                    let rootEpoch = WorkspaceCodemapRootEpoch(
                        rootID: root.id,
                        rootLifetimeID: state.lifetimeID
                    )
                    let session = codemapSessionsByRootEpoch[rootEpoch]
                    let launch = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch]
                    let retry = codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch]
                    let exhaustion = codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch]
                    let authority = session?.authority
                        ?? launch?.authority
                        ?? codemapEligibilityFlightsByRootEpoch[rootEpoch]?.authority
                        ?? codemapCompletedEligibilityByRootEpoch[rootEpoch]?.authority
                        ?? retry?.authority
                    let launchSnapshot = launch.map {
                        CodemapGraphStatusLaunchSnapshot(
                            id: $0.id,
                            phase: $0.phase,
                            retryAttempt: $0.retryAttempt,
                            taskPresent: $0.task != nil,
                            createdUptimeNanoseconds: $0.createdUptimeNanoseconds,
                            phaseEnteredUptimeNanoseconds: $0.phaseEnteredUptimeNanoseconds,
                            retry: retry.map {
                                CodemapGraphStatusRetrySnapshot(
                                    attempt: $0.attempt,
                                    deadlineUptimeNanoseconds: $0.deadlineNanoseconds
                                )
                            },
                            retryExhaustion: exhaustion.map {
                                CodemapGraphStatusRetryExhaustionSnapshot(
                                    attempt: $0.attempt,
                                    uptimeNanoseconds: $0.uptimeNanoseconds
                                )
                            }
                        )
                    }
                    return (
                        rootEpoch: rootEpoch,
                        rootKind: root.kind,
                        catalogGeneration: authority?.catalogGeneration
                            ?? catalogGenerationsByRootID[root.id]
                            ?? 0,
                        ingressGeneration: authority?.ingressGeneration
                            ?? codemapAuthorityGenerationsByRootEpoch[rootEpoch]
                            ?? 0,
                        eligibilityFlightPresent: codemapEligibilityFlightsByRootEpoch[rootEpoch] != nil,
                        launch: launchSnapshot,
                        engine: session?.engine
                    )
                }

            var accountingByEngine: [ObjectIdentifier: WorkspaceCodemapBindingEngineAccounting] = [:]
            var roots: [CodemapGraphStatusRootSnapshot] = []
            for capture in captures {
                let accounting: WorkspaceCodemapBindingEngineAccounting?
                let admission: CodemapGraphStatusAdmissionSnapshot?
                let manifest: CodemapGraphStatusManifestSnapshot?
                let engineEvents: WorkspaceCodemapGraphIndexDebugEventPage?
                if let engine = capture.engine {
                    let identity = ObjectIdentifier(engine)
                    if let existing = accountingByEngine[identity] {
                        accounting = existing
                    } else {
                        let observed = await engine.accounting()
                        accountingByEngine[identity] = observed
                        accounting = observed
                    }
                    let observedAdmission = await engine.debugGraphIndexAdmissionSnapshot(
                        rootEpoch: capture.rootEpoch
                    )
                    admission = CodemapGraphStatusAdmissionSnapshot(
                        metrics: observedAdmission.metrics,
                        queueWaitMilliseconds: observedAdmission.queueWaitMilliseconds
                    )
                    let observedManifest = await engine.debugManifestFailureSnapshot(
                        rootEpoch: capture.rootEpoch
                    )
                    let observedManifestMeasurements = await engine.debugManifestMeasurementSnapshot(
                        rootEpoch: capture.rootEpoch
                    )
                    let writerActivity = await engine.debugManifestWriterActivity(rootEpoch: capture.rootEpoch)
                    manifest = CodemapGraphStatusManifestSnapshot(
                        failureCounts: observedManifest.counts,
                        lastFailure: observedManifest.lastFailure,
                        measurements: observedManifestMeasurements,
                        writerActivity: writerActivity
                    )
                    engineEvents = includeEvents
                        ? await engine.debugGraphIndexEvents(
                            rootID: capture.rootEpoch.rootID,
                            sinceOrdinal: sinceEngineOrdinal,
                            limit: eventLimit
                        )
                        : nil
                } else {
                    accounting = nil
                    admission = nil
                    manifest = nil
                    engineEvents = nil
                }
                let milestones = codemapGraphIndexBuildStoreEvents
                    .filter { $0.rootEpoch == capture.rootEpoch }
                    .map {
                        CodemapGraphStatusStoreEventSnapshot(
                            ordinal: $0.ordinal,
                            rootEpoch: $0.rootEpoch,
                            kind: $0.kind.rawValue,
                            launchPhase: CodemapFullLoadDebugSupport.launchPhaseName($0.launchPhase),
                            uptimeNanoseconds: $0.uptimeNanoseconds
                        )
                    }
                roots.append(CodemapGraphStatusRootSnapshot(
                    rootEpoch: capture.rootEpoch,
                    catalogGeneration: capture.catalogGeneration,
                    ingressGeneration: capture.ingressGeneration,
                    rootKind: capture.rootKind,
                    eligibilityFlightPresent: capture.eligibilityFlightPresent,
                    launch: capture.launch,
                    job: accounting?.graphIndexRoots.first { $0.rootEpoch == capture.rootEpoch },
                    admission: admission,
                    manifest: manifest,
                    milestones: milestones,
                    engineEvents: engineEvents
                ))
            }
            let accountings = Array(accountingByEngine.values)
            return CodemapGraphStatusSnapshot(
                sampledUptimeNanoseconds: codemapGraphIndexBuildRetryPolicy.nowNanoseconds(),
                roots: roots,
                storeEvents: includeEvents
                    ? debugCodemapGraphIndexStoreEvents(
                        rootID: rootID,
                        sinceOrdinal: sinceStoreOrdinal,
                        limit: eventLimit
                    )
                    : nil,
                graphIndexJobCount: accountings.reduce(0) { $0 + $1.graphIndexJobCount },
                queuedGraphIndexBatchCount: accountings.reduce(0) {
                    $0 + $1.queuedGraphIndexBatchCount
                },
                activeGraphIndexBatchCount: accountings.reduce(0) {
                    $0 + $1.activeGraphIndexBatchCount
                },
                drainingGraphIndexTaskCount: accountings.reduce(0) {
                    $0 + $1.drainingGraphIndexTaskCount
                }
            )
        }

        package func debugCodemapFullLoadAggregateSnapshot(
            expectedWorkspaceID: UUID
        ) async -> CodemapFullLoadAggregateSnapshot {
            let initial = debugCaptureCodemapFullLoadUniverse()
            let sampled = DispatchTime.now().uptimeNanoseconds
            guard !initial.isEmpty else {
                return CodemapFullLoadAggregateSnapshot(
                    expectedWorkspaceID: expectedWorkspaceID,
                    state: .incompleteDiagnostics,
                    sampledUptimeNanoseconds: sampled,
                    visibleRootCount: 0,
                    eligibleRootCount: 0,
                    readyRootCount: 0,
                    terminalIneligibleRootCount: 0,
                    excludedRootCount: 0,
                    pendingRootCount: 0,
                    failedRootCount: 0,
                    supersededRootCount: 0,
                    cohort: "mixed",
                    roots: [],
                    metrics: [:],
                    resources: [:],
                    queueWaitMilliseconds: []
                )
            }

            var observations: [WorkspaceCodemapRootEpoch: DebugCodemapFullLoadEngineObservation] = [:]
            for capture in initial {
                guard let engine = capture.engine else {
                    observations[capture.rootEpoch] = DebugCodemapFullLoadEngineObservation(
                        graph: nil,
                        accounting: nil,
                        queueWaitMilliseconds: [],
                        sourceMode: nil
                    )
                    continue
                }
                let graph = await engine.selectionGraph(rootEpoch: capture.rootEpoch)?.incrementalAccounting()
                let accounting = await engine.accounting()
                let admission = await engine.debugGraphIndexAdmissionSnapshot(rootEpoch: capture.rootEpoch)
                let sourceMode = await engine.sourceMode(rootEpoch: capture.rootEpoch)
                observations[capture.rootEpoch] = DebugCodemapFullLoadEngineObservation(
                    graph: graph,
                    accounting: accounting,
                    queueWaitMilliseconds: admission.queueWaitMilliseconds,
                    sourceMode: sourceMode
                )
            }

            let revalidated = debugCaptureCodemapFullLoadUniverse()
            let universeIsCurrent = CodemapFullLoadDebugSupport.universeMatches(
                initial.map(\.identity),
                revalidated.map(\.identity)
            )
            let roots = initial.map { capture in
                debugCodemapFullLoadRootSnapshot(
                    capture: capture,
                    observation: observations[capture.rootEpoch],
                    universeIsCurrent: universeIsCurrent
                )
            }

            let metrics = roots.reduce(into: [String: UInt64]()) {
                $0 = CodemapFullLoadDebugSupport.adding($0, $1.metrics)
            }
            let resources = roots.reduce(into: [String: UInt64]()) {
                $0 = CodemapFullLoadDebugSupport.adding($0, $1.resources)
            }
            let queueWaitMilliseconds = roots.flatMap(\.queueWaitMilliseconds)
            let proofCount = roots.count(where: { $0.state == .ready })
            let ineligibleCount = roots.count(where: { $0.state == .terminalIneligible })
            let excludedCount = roots.count(where: { $0.state == .excluded })
            let pendingCount = roots.count(where: { $0.state == .pending })
            let failedCount = roots.count(where: { $0.state == .failed })
            let supersededCount = roots.count(where: { $0.state == .superseded })
            let eligibleCount = proofCount + pendingCount + failedCount + supersededCount

            return CodemapFullLoadAggregateSnapshot(
                expectedWorkspaceID: expectedWorkspaceID,
                state: CodemapFullLoadDebugSupport.aggregateState(for: roots),
                sampledUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                visibleRootCount: roots.count,
                eligibleRootCount: eligibleCount,
                readyRootCount: proofCount,
                terminalIneligibleRootCount: ineligibleCount,
                excludedRootCount: excludedCount,
                pendingRootCount: pendingCount,
                failedRootCount: failedCount,
                supersededRootCount: supersededCount,
                cohort: CodemapFullLoadDebugSupport.cohort(metrics: metrics),
                roots: roots,
                metrics: metrics,
                resources: resources,
                queueWaitMilliseconds: queueWaitMilliseconds
            )
        }

        func debugCaptureCodemapFullLoadUniverse() -> [DebugCodemapFullLoadCapture] {
            rootsForPathLookup(scope: .visibleWorkspace)
                .sorted { $0.id.uuidString < $1.id.uuidString }
                .compactMap { root in
                    guard let state = rootStatesByID[root.id] else { return nil }
                    let rootEpoch = WorkspaceCodemapRootEpoch(
                        rootID: root.id,
                        rootLifetimeID: state.lifetimeID
                    )
                    let session = codemapSessionsByRootEpoch[rootEpoch]
                    let launch = codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch]
                    let completed = codemapCompletedEligibilityByRootEpoch[rootEpoch]
                    let authority = session?.authority
                        ?? launch?.authority
                        ?? codemapEligibilityFlightsByRootEpoch[rootEpoch]?.authority
                        ?? completed?.authority
                        ?? codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch]?.authority
                    let terminalReason: WorkspaceCodemapRootTerminalUnavailableReason? = if case let .terminal(reason)? = completed?.result {
                        reason
                    } else {
                        nil
                    }
                    let milestones = codemapGraphIndexBuildStoreEvents
                        .filter { $0.rootEpoch == rootEpoch }
                        .map {
                            CodemapFullLoadMilestone(
                                kind: $0.kind.rawValue,
                                uptimeNanoseconds: $0.uptimeNanoseconds
                            )
                        }
                    return DebugCodemapFullLoadCapture(
                        rootEpoch: rootEpoch,
                        catalogGeneration: authority?.catalogGeneration
                            ?? catalogGenerationsByRootID[root.id]
                            ?? 0,
                        ingressGeneration: authority?.ingressGeneration
                            ?? codemapAuthorityGenerationsByRootEpoch[rootEpoch]
                            ?? 0,
                        rootKind: root.kind,
                        launchPhase: launch?.phase,
                        terminalReason: terminalReason,
                        engine: session?.engine,
                        milestones: milestones
                    )
                }
        }

        func debugCodemapFullLoadRootSnapshot(
            capture: DebugCodemapFullLoadCapture,
            observation: DebugCodemapFullLoadEngineObservation?,
            universeIsCurrent: Bool
        ) -> CodemapFullLoadRootSnapshot {
            let accounting = observation?.accounting
            let metrics = accounting.map(CodemapFullLoadDebugSupport.metrics) ?? [:]
            let resources = accounting.map(CodemapFullLoadDebugSupport.resources) ?? [:]
            let launchPhase = capture.launchPhase.map(CodemapFullLoadDebugSupport.launchPhaseName)

            guard universeIsCurrent else {
                return CodemapFullLoadRootSnapshot(
                    rootEpoch: capture.rootEpoch,
                    catalogGeneration: capture.catalogGeneration,
                    ingressGeneration: capture.ingressGeneration,
                    rootKind: CodemapFullLoadDebugSupport.rootKindName(capture.rootKind),
                    sourceKind: observation?.sourceMode?.sourceKind,
                    manifestMode: observation?.sourceMode?.manifestMode,
                    state: .superseded,
                    reason: "visible_root_universe_or_epoch_changed",
                    launchPhase: launchPhase,
                    graphIndexPhase: nil,
                    supportedCandidateCount: nil,
                    processedCandidateCount: nil,
                    terminalCount: nil,
                    lastGraphChangeSequence: nil,
                    readyUptimeNanoseconds: nil,
                    metrics: metrics,
                    resources: resources,
                    queueWaitMilliseconds: observation?.queueWaitMilliseconds ?? [],
                    milestones: capture.milestones
                )
            }

            var state: CodemapFullLoadRootState = .pending
            var reason: String?
            var graphIndexPhase: String?
            var supportedCandidateCount: UInt64?
            var processedCandidateCount: UInt64?
            var terminalCount: UInt64?
            var lastGraphChangeSequence: UInt64?
            var readyUptimeNanoseconds: UInt64?

            if let terminalReason = capture.terminalReason {
                state = .terminalIneligible
                reason = terminalReason.rawValue
            } else {
                if let graph = observation?.graph {
                    lastGraphChangeSequence = graph.graphRevision
                    if let revoked = graph.revocationReason {
                        state = .superseded
                        reason = "graph_revoked_\(revoked)"
                    } else if let coverage = graph.coverage, coverage.isComplete,
                              graph.appliedGeneration == graph.observedGeneration,
                              !graph.updatesPending,
                              !graph.reconciling
                    {
                        state = .ready
                        graphIndexPhase = "ready"
                        supportedCandidateCount = coverage.supportedCount
                        processedCandidateCount = coverage.classifiedCount
                        terminalCount = coverage.terminalCount
                        readyUptimeNanoseconds = graph.lastCommittedUptimeNanoseconds
                    } else {
                        state = .pending
                        graphIndexPhase = graph.reconciling ? "reconciling" : "indexing"
                        supportedCandidateCount = graph.coverage?.supportedCount
                        processedCandidateCount = graph.coverage?.classifiedCount
                        terminalCount = graph.coverage?.terminalCount
                        reason = graph.updatesPending ? "graph_updates_pending" : nil
                    }
                } else if capture.launchPhase == .handedOff {
                    state = .failed
                    reason = "eligible_root_missing_graph_after_handoff"
                } else if capture.launchPhase == .cancelled || capture.launchPhase == .superseded {
                    state = .failed
                    reason = "graph_index_launch_\(launchPhase ?? "terminal")"
                } else {
                    reason = "awaiting_eligibility_setup_or_graph"
                }
            }

            return CodemapFullLoadRootSnapshot(
                rootEpoch: capture.rootEpoch,
                catalogGeneration: capture.catalogGeneration,
                ingressGeneration: capture.ingressGeneration,
                rootKind: CodemapFullLoadDebugSupport.rootKindName(capture.rootKind),
                sourceKind: observation?.sourceMode?.sourceKind,
                manifestMode: observation?.sourceMode?.manifestMode,
                state: state,
                reason: reason,
                launchPhase: launchPhase,
                graphIndexPhase: graphIndexPhase,
                supportedCandidateCount: supportedCandidateCount,
                processedCandidateCount: processedCandidateCount,
                terminalCount: terminalCount,
                lastGraphChangeSequence: lastGraphChangeSequence,
                readyUptimeNanoseconds: readyUptimeNanoseconds,
                metrics: metrics,
                resources: resources,
                queueWaitMilliseconds: observation?.queueWaitMilliseconds ?? [],
                milestones: capture.milestones
            )
        }

        package func debugCodemapEnginePresent(rootID: UUID) -> Bool {
            debugCodemapBindingEngine(rootID: rootID) != nil
        }

        /// Real source and manifest mode of the newest engine-backed session for this root.
        /// Derived from live session state, not from eligibility text.
        package func debugCodemapRootSourceMode(rootID: UUID) async -> WorkspaceCodemapRootSourceMode? {
            guard let (rootEpoch, engine) = debugCodemapBindingEngine(rootID: rootID) else {
                return nil
            }
            return await engine.sourceMode(rootEpoch: rootEpoch)
        }

        func codemapBindingEngineAccountingForTesting(
            rootID: UUID
        ) async -> WorkspaceCodemapBindingEngineAccounting? {
            guard let owner = debugCodemapBindingEngine(rootID: rootID) else { return nil }
            return await owner.engine.accounting()
        }

        func debugSetCodemapGraphIndexExecutionStateForTesting(
            rootID: UUID,
            state: WorkspaceCodemapGraphIndexExecutionState
        ) -> Bool {
            guard let root = rootStatesByID[rootID] else { return false }
            let rootEpoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: root.lifetimeID)
            codemapGraphIndexExecutionStatesByRootEpoch[rootEpoch] = state
            publishCodemapRootStatusesIfChanged()
            return true
        }

        func debugCodemapBindingEngine(
            rootID: UUID
        ) -> (rootEpoch: WorkspaceCodemapRootEpoch, engine: WorkspaceCodemapBindingEngine)? {
            let matchingSessions: [(key: WorkspaceCodemapRootEpoch, value: CodemapRootSession)] =
                codemapSessionsByRootEpoch.filter {
                    $0.key.rootID == rootID && $0.value.engine != nil
                }
            let newestSession: (key: WorkspaceCodemapRootEpoch, value: CodemapRootSession)? =
                matchingSessions.max { lhs, rhs in
                    lhs.value.authority.catalogGeneration < rhs.value.authority.catalogGeneration
                }
            guard let newestSession,
                  let engine = newestSession.value.engine
            else { return nil }
            return (newestSession.key, engine)
        }

        func debugForgetCodemapGraphIndexAdmissionHold(_ holdID: UUID) {
            debugCodemapGraphIndexHoldOwners.removeValue(forKey: holdID)
            debugCodemapGraphIndexHoldExpiryTasks.removeValue(forKey: holdID)
        }

        func setRootLoadWillStartHandler(_ handler: (@Sendable (String) async -> Void)?) {
            rootLoadWillStartHandler = handler
        }

        func setRootLoadWillReturnHandlerForTesting(_ handler: (@Sendable (String, UUID) async -> Void)?) {
            rootLoadWillReturnHandlerForTesting = handler
        }

        func setRootLoadWaiterDidEnterHandlerForTesting(_ handler: (@Sendable (String, Bool) -> Void)?) {
            rootLoadWaiterDidEnterHandlerForTesting = handler
        }

        func setObserveRepositoryExcludesWillBeginHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            observeRepositoryExcludesWillBeginHandlerForTesting = handler
        }

        /// Lifetime fixtures must join this task before dropping the store's final owner.
        func setRootLoadCleanupTaskDidLaunchHandlerForTesting(
            _ handler: (@Sendable (Task<Void, Never>) -> Void)?
        ) {
            rootLoadCleanupTaskDidLaunchHandlerForTesting = handler
        }

        func setRootLoadSettlementHandlerForTesting(
            _ handler: (@Sendable (String, RootLoadSettlementPhase) async -> Void)?
        ) {
            rootLoadSettlementHandlerForTesting = handler
        }

        func setSessionWorktreeDrainDidEnterLoadFlightWaitHandler(
            _ handler: (@Sendable () -> Void)?
        ) {
            sessionWorktreeDrainDidEnterLoadFlightWaitHandler = handler
        }

        func sessionWorktreeDrainLoadFlightWaiterCountForTesting() -> Int {
            sessionWorktreeDrainLoadFlightWaiterCount
        }

        func setRootLoadDidJoinInFlightHandler(_ handler: (@Sendable (String) async -> Void)?) {
            rootLoadDidJoinInFlightHandler = handler
        }

        func setRootUnloadDidDetachHandler(_ handler: (@Sendable ([String]) async -> Void)?) {
            rootUnloadDidDetachHandler = handler
        }

        func setEnsureIndexedFilesEligibilityDidResolveHandler(_ handler: (@Sendable (UUID, String) async -> Void)?) {
            ensureIndexedFilesEligibilityDidResolveHandler = handler
        }

        func setContextBuilderSelectionCandidateEligibilityDidResolveHandler(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            contextBuilderSelectionCandidateEligibilityDidResolveHandler = handler
        }

        func setContextBuilderSelectionCandidateDidRegisterHandler(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            contextBuilderSelectionCandidateDidRegisterHandler = handler
        }

        func setInteractiveReadFingerprintDidResolveHandlerForTesting(
            _ handler: (@Sendable () async -> Void)?
        ) {
            interactiveReadFingerprintDidResolveHandler = handler
        }

        func setExplicitMaterializationDidAcquireCodemapFenceHandlerForTesting(
            _ handler: (@Sendable (FileSystemService) async -> Void)?
        ) {
            explicitMaterializationDidAcquireCodemapFenceHandler = handler
        }

        func setRootLifetimeTokenWillRevokeHandlerForTesting(
            _ handler: (@Sendable (UUID, Bool) -> Void)?
        ) {
            rootLifetimeTokenWillRevokeHandlerForTesting = handler
        }

        func replaceRootLifetimeForTesting(rootID: UUID) throws {
            guard let state = rootStatesByID[rootID] else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
            rootLifetimeTokensByID.updateValue(WorkspaceContextRootLifetimeToken(), forKey: rootID)?.revoke()
            rootStatesByID[rootID] = RootState(
                lifetimeID: UUID(),
                root: state.root,
                service: state.service,
                folderIDsByRelativePath: state.folderIDsByRelativePath,
                fileIDsByRelativePath: state.fileIDsByRelativePath,
                childFolderIDsByFolderID: state.childFolderIDsByFolderID,
                childFileIDsByFolderID: state.childFileIDsByFolderID,
                fileExtensionCounts: state.fileExtensionCounts
            )
        }

        func contentReadSchedulerOwnerIDsForTesting() -> (search: UUID, interactive: UUID) {
            (searchContentSchedulerOwnerID, interactiveReadSchedulerOwnerID)
        }

        func setContentPhysicalReadHandlerForTesting(
            rootID: UUID,
            _ handler: (@Sendable () throws -> Void)?
        ) async throws {
            let state = try state(for: rootID)
            await state.service.setContentPhysicalReadHandlerForTesting(handler)
        }

        func setPublishedGitArtifactIngressDidRegisterHandler(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            publishedGitArtifactIngressDidRegisterHandler = handler
        }

        func setPostWriteCatalogRegistrationDidBeginHandler(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            postWriteCatalogRegistrationDidBeginHandler = handler
        }

        func setWatcherSinkWillApplyHandler(_ handler: (@Sendable (UUID) async -> Void)?) {
            watcherSinkWillApplyHandler = handler
        }

        func setPublisherIngressWillWaitHandler(_ handler: (@Sendable (Set<UUID>) async -> Void)?) {
            publisherIngressWillWaitHandler = handler
        }

        func setWatcherPublisherIngressDidOpenHandler(_ handler: (@Sendable (UUID, UUID) async -> Void)?) {
            watcherPublisherIngressDidOpenHandler = handler
        }

        func setWatcherInfrastructureDidJoinFlightHandler(_ handler: (@Sendable (UUID, UUID) async -> Void)?) {
            watcherInfrastructureDidJoinFlightHandler = handler
        }

        func watcherInfrastructureFlightCountForTesting(rootID: UUID) -> Int {
            watcherInfrastructureFlightsByKey.keys.count(where: { $0.rootID == rootID })
        }

        func setWatcherServiceStateWillReconcileHandler(_ handler: (@Sendable (UUID, Bool) async -> Void)?) {
            watcherServiceStateWillReconcileHandler = handler
        }

        func setWatcherStopWillBeginHandler(_ handler: (@Sendable (UUID) async -> Void)?) {
            watcherStopWillBeginHandler = handler
        }

        func setWrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            wrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandler = handler
        }

        func setPostWriteCatalogRegistrationDidReturnHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            postWriteCatalogRegistrationDidReturnHandler = handler
        }

        func setWrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            wrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandler = handler
        }

        func setRootUnloadTerminationDidCompleteHandler(
            _ handler: (@Sendable (WorkspaceRootUnloadTerminationDiagnostics) async -> Void)?
        ) {
            rootUnloadTerminationDidCompleteHandler = handler
        }

        func setAppliedIngressDidCaptureWatermarksHandler(_ handler: (@Sendable ([UUID: UInt64]) async -> Void)?) {
            appliedIngressDidCaptureWatermarksHandler = handler
        }

        func setScopedIngressBarrierWillFlushHandler(_ handler: (@Sendable (UUID) async -> Void)?) {
            scopedIngressBarrierWillFlushHandler = handler
        }

        func setExactFileCandidateProbeGateForTesting(
            purpose: ExactFileCandidatePurpose,
            rootID: UUID,
            serialPosition: Int,
            wait: @escaping @Sendable () async -> Void
        ) {
            exactFileGateForTesting = ExactFileGateForTesting(
                target: .candidateProbe(
                    purpose: purpose,
                    rootID: rootID,
                    serialPosition: serialPosition
                ),
                wait: wait
            )
        }

        func setExactFileSuspensionGateForTesting(
            point: ExactFileSuspensionPoint,
            rootID: UUID,
            wait: @escaping @Sendable () async -> Void
        ) {
            exactFileGateForTesting = ExactFileGateForTesting(
                target: .suspension(point: point, rootID: rootID),
                wait: wait
            )
        }

        func clearExactFileCandidateProbeGateForTesting() {
            exactFileGateForTesting = nil
        }

        func replaceRootLifetimeAndServiceKeepingCatalogForTesting(
            rootID: UUID,
            service: FileSystemService
        ) -> UUID? {
            guard let state = rootStatesByID[rootID] else { return nil }
            let replacementLifetimeID = UUID()
            rootLifetimeTokensByID.updateValue(WorkspaceContextRootLifetimeToken(), forKey: rootID)?.revoke()
            rootStatesByID[rootID] = RootState(
                lifetimeID: replacementLifetimeID,
                root: state.root,
                service: service,
                folderIDsByRelativePath: state.folderIDsByRelativePath,
                fileIDsByRelativePath: state.fileIDsByRelativePath,
                childFolderIDsByFolderID: state.childFolderIDsByFolderID,
                childFileIDsByFolderID: state.childFileIDsByFolderID,
                fileExtensionCounts: state.fileExtensionCounts
            )
            return replacementLifetimeID
        }

        func installCodemapCleanupFlightForTesting(
            rootID: UUID,
            chainAfterExisting: Bool = false,
            wait: @escaping @Sendable () async -> Void
        ) -> Bool {
            let predecessor = codemapCleanupFlightsByRootID[rootID]
            guard (predecessor != nil) == chainAfterExisting,
                  let state = rootStatesByID[rootID]
            else { return false }
            let cleanupID = UUID()
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: rootID,
                rootLifetimeID: state.lifetimeID
            )
            let task = Task { [weak self] in
                if let predecessor {
                    await predecessor.task.value
                }
                await wait()
                await self?.finishCodemapCleanup(rootID: rootID, cleanupID: cleanupID)
            }
            codemapCleanupFlightsByRootID[rootID] = CodemapCleanupFlight(
                id: cleanupID,
                rootEpoch: rootEpoch,
                task: task
            )
            return true
        }

        func codemapRootMutationFenceIsHeldForTesting(rootID: UUID) -> Bool {
            guard let state = rootStatesByID[rootID] else { return false }
            let epoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
            return codemapRootMutationFenceTokensByRootEpoch[epoch] != nil
        }

        func codemapCleanupIsPendingForTesting(rootID: UUID) -> Bool {
            codemapCleanupFlightsByRootID[rootID] != nil
        }

        func codemapCleanupWaiterCountForTesting(rootID: UUID) -> Int {
            guard let cleanupID = codemapCleanupFlightsByRootID[rootID]?.id else { return 0 }
            return codemapCleanupWaitersByCleanupID[cleanupID]?.count ?? 0
        }

        func codemapPathInvalidationWaiterCountForTesting(rootID: UUID) -> Int {
            guard let state = rootStatesByID[rootID] else { return 0 }
            let epoch = WorkspaceCodemapRootEpoch(rootID: rootID, rootLifetimeID: state.lifetimeID)
            guard let flightID = codemapPathInvalidationFlightsByRootEpoch[epoch]?.id else { return 0 }
            return codemapPathInvalidationWaitersByFlightID[flightID]?.count ?? 0
        }

        func awaitExactFileSuspensionGateForTesting(
            point: ExactFileSuspensionPoint,
            rootID: UUID
        ) async {
            guard let gate = exactFileGateForTesting,
                  case let .suspension(gatePoint, gateRootID) = gate.target,
                  gatePoint == point,
                  gateRootID == rootID
            else { return }
            await gate.wait()
        }

        func setWatcherActivationFailureForNewServicesForTesting(
            _ failurePoint: FileSystemService.WatcherActivationFailurePoint?
        ) {
            watcherActivationFailurePointForNewServicesForTesting = failurePoint
        }

        func setSeededShardPreparationFailureForTesting(_ enabled: Bool) {
            seededShardPreparationShouldFailForTesting = enabled
        }

        func setPendingSeededRootDidBecomeReadyHandler(
            _ handler: (@Sendable (String) async -> Void)?
        ) {
            pendingSeededRootDidBecomeReadyHandler = handler
        }

        func setPendingSeededRootDidActivateHandler(
            _ handler: (@Sendable (String) async -> Void)?
        ) {
            pendingSeededRootDidActivateHandler = handler
        }

        func setSeededPublicationActivationFailureForTesting(_ shouldFail: Bool) {
            seededPublicationActivationShouldFailForTesting = shouldFail
        }

        func handleSeededAuthorityInvalidationForTesting(
            _ event: GitWorkspaceAuthorityInvalidationEvent
        ) {
            handleSeededAuthorityInvalidation(event)
        }

        func publishedSeededAuthoritySnapshotForTesting(
            rootID: UUID
        ) -> PublishedSeededAuthorityDebugSnapshot? {
            guard let state = publishedSeededAuthorityStatesByRootID[rootID] else { return nil }
            return PublishedSeededAuthorityDebugSnapshot(
                epoch: state.epoch,
                isBlocked: state.isBlocked,
                activeMutationDepth: state.activeMutationDepth,
                isReconciling: state.isReconciling,
                reconciliationFailed: state.reconciliationFailed,
                waiterCount: publishedSeededAuthorityWaitersByRootID[rootID]?.count ?? 0,
                fullCrawlCount: publishedSeededAuthorityFullCrawlCountsByRootID[rootID] ?? 0
            )
        }

        func publishedSeededAuthorityIsCurrentForTesting(rootID: UUID) -> Bool {
            publishedSeededAuthorityIsQueryable(rootID: rootID)
        }

        func publishedSeededAuthorityRepositoryKeyForTesting(rootID: UUID) -> GitWorkspaceAuthorityRepositoryKey? {
            publishedSeededAuthorityFencesByRootID[rootID]?.repositoryKey
        }

        func waitForPublishedSeededAuthorityReconciliationForTesting(rootID: UUID) async {
            while let task = seededAuthorityReconciliationTasksByRootID[rootID] {
                await task.value
            }
        }

        func waitForPublishedSeededAuthorityWaiterForTesting(rootID: UUID) async {
            while publishedSeededAuthorityWaitersByRootID[rootID]?.isEmpty != false {
                await Task.yield()
            }
        }

        func waitForPublishedSeededAuthorityMutationDepthForTesting(
            rootID: UUID,
            atLeast expectedDepth: Int
        ) async {
            while (publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth ?? 0) < expectedDepth {
                await Task.yield()
            }
        }

        func scopedIngressBarrierStatsForTesting(rootID: UUID) -> ScopedIngressBarrierStats {
            ScopedIngressBarrierStats(
                launchCount: scopedIngressBarrierLaunchCountsByRootID[rootID] ?? 0,
                joinCount: scopedIngressBarrierJoinCountsByRootID[rootID] ?? 0,
                successorCount: scopedIngressBarrierSuccessorCountsByRootID[rootID] ?? 0,
                coalescedSuccessorCount: scopedIngressBarrierCoalescedSuccessorCountsByRootID[rootID] ?? 0,
                noopCount: scopedIngressBarrierNoopCountsByRootID[rootID] ?? 0
            )
        }

        func scopedIngressBarrierFlightCountForTesting() -> Int {
            scopedIngressBarrierFlightStatesByRootID.values.reduce(0) { count, state in
                count + (state.active == nil ? 0 : 1) + (state.pending == nil ? 0 : 1)
            }
        }

        func resetScopedIngressBarrierDiagnosticsForTesting(rootID: UUID) {
            scopedIngressBarrierLaunchCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierJoinCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierSuccessorCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierCoalescedSuccessorCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierCompletionCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierNoopCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierTotalWaitMillisecondsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierMaxWaitMillisecondsByRootID.removeValue(forKey: rootID)
            lastCompletedScopedIngressBarrierByRootID.removeValue(forKey: rootID)
            completedScopedIngressBarrierCutsByRootID.removeValue(forKey: rootID)
        }

        func fileSystemServiceForTesting(rootID: UUID) -> FileSystemService? {
            rootStatesByID[rootID]?.service
        }

        package func debugApplyEditsRebaseProbePathSnapshot(
            fullPath rawFullPath: String,
            rootScope: WorkspaceLookupRootScope
        ) -> ApplyEditsRebaseProbePathSnapshot? {
            let fullPath = StandardizedPath.absolute(rawFullPath)
            guard let root = rootsForPathLookup(scope: rootScope)
                .filter({ StandardizedPath.isDescendant(fullPath, of: $0.standardizedFullPath) })
                .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count }),
                let state = rootStatesByID[root.id]
            else { return nil }
            let relativePath = URL(fileURLWithPath: fullPath)
                .relativePath(from: URL(fileURLWithPath: root.standardizedFullPath))
            guard let file = file(rootID: root.id, relativePath: relativePath),
                  file.standardizedFullPath == fullPath
            else { return nil }
            return ApplyEditsRebaseProbePathSnapshot(
                rootID: root.id,
                rootLifetimeID: state.lifetimeID,
                rootToken: state.service.diagnosticRootToken,
                rootPath: root.standardizedFullPath,
                fileID: file.id,
                fullPath: file.standardizedFullPath,
                relativePath: file.standardizedRelativePath,
                isSessionWorktree: root.kind == .sessionWorktree,
                producedAppliedIndexGeneration: appliedIndexGenerationsByRootID[root.id] ?? 0
            )
        }

        package func readSearchRootDiagnosticsSnapshot(
            recentPublicationLimit: Int = 8
        ) async -> [ReadSearchRootDiagnosticsSnapshot] {
            let requestedLimit = min(max(0, recentPublicationLimit), Self.publicationInvalidationSampleLimit)
            var snapshots: [ReadSearchRootDiagnosticsSnapshot] = []
            snapshots.reserveCapacity(rootLoadOrder.count)
            for rootID in rootLoadOrder {
                guard let state = rootStatesByID[rootID] else { continue }
                let history = publicationInvalidationHistoryByRootID[rootID] ?? PublicationInvalidationHistoryState()
                let freshness = await state.service.freshnessWorkDiagnosticsSnapshot()
                let watcherActive = await state.service.isWatchingForChangesForTesting()
                snapshots.append(ReadSearchRootDiagnosticsSnapshot(
                    rootID: rootID,
                    rootToken: state.service.diagnosticRootToken,
                    rootPath: state.root.standardizedFullPath,
                    rootKind: Self.rootKindDiagnosticLabel(state.root.kind),
                    crawlCount: rootCrawlCountsByRootID[rootID] ?? 0,
                    watcherActive: watcherActive,
                    explicitWatcherDemand: explicitWatcherDemandRootIDs.contains(rootID),
                    sessionWorktreeOwnerCount: sessionWorktreeOwnerCount(rootID: rootID, lifetimeID: state.lifetimeID),
                    ingress: publisherIngressCoordinator.debugSnapshot(rootID: rootID),
                    barrier: scopedIngressBarrierDebugSnapshot(rootID: rootID),
                    freshness: freshness,
                    invalidation: PublicationInvalidationHistoryDebugSnapshot(
                        retainedSampleLimit: Self.publicationInvalidationSampleLimit,
                        totalObservedPublicationCount: history.totalObservedPublicationCount,
                        droppedPublicationSampleCount: max(0, history.totalObservedPublicationCount - history.samples.count),
                        samples: requestedLimit == 0 ? [] : Array(history.samples.suffix(requestedLimit))
                    ),
                    producedAppliedIndexGeneration: appliedIndexGenerationsByRootID[rootID] ?? 0
                ))
            }
            return snapshots
        }

        package func storeWorkDiagnosticsSnapshot() -> StoreWorkDiagnosticsSnapshot {
            StoreWorkDiagnosticsSnapshot(
                invalidations: catalogInvalidationHistory,
                catalogRebuild: CatalogRebuildDebugSnapshot(
                    rebuildCount: catalogRebuildCount,
                    filterMicroseconds: catalogRebuildFilterMicroseconds,
                    sortMicroseconds: catalogRebuildSortMicroseconds,
                    fileSortMicroseconds: catalogRebuildFileSortMicroseconds,
                    folderSortMicroseconds: catalogRebuildFolderSortMicroseconds,
                    sortResidualMicroseconds: catalogRebuildSortResidualMicroseconds,
                    sortReconciliationDeltaMicroseconds: catalogRebuildSortReconciliationDeltaMicroseconds,
                    sortInvocationCount: catalogRebuildSortInvocationCount,
                    sortFileInputCount: catalogRebuildSortFileInputCount,
                    sortFolderInputCount: catalogRebuildSortFolderInputCount,
                    materializationMicroseconds: catalogRebuildMaterializationMicroseconds,
                    pathIndexKeyMicroseconds: catalogRebuildPathIndexKeyMicroseconds,
                    pathIndexConstructionMicroseconds: catalogRebuildPathIndexConstructionMicroseconds,
                    compositionCacheResidualMicroseconds: catalogRebuildCompositionCacheResidualMicroseconds,
                    totalMicroseconds: catalogRebuildTotalMicroseconds,
                    lastFileCount: catalogRebuildLastFileCount,
                    lastRootCount: catalogRebuildLastRootCount
                ),
                rootCatalogShards: rootCatalogShardDebugSnapshot()
            )
        }

        func recordCatalogInvalidation(
            reasons: Set<CatalogInvalidationReason>,
            affectedRootIDs: Set<UUID>,
            affectedRootKinds: Set<WorkspaceRootKind>,
            evictedScopes: [WorkspaceLookupRootScope]
        ) {
            nextCatalogInvalidationSequence &+= 1
            catalogInvalidationHistory.append(CatalogInvalidationDebugEvent(
                sequence: nextCatalogInvalidationSequence,
                reasons: reasons.map(\.rawValue).sorted(),
                affectedRootIDs: affectedRootIDs.sorted { $0.uuidString < $1.uuidString },
                affectedRootKinds: affectedRootKinds.map(Self.rootKindDiagnosticLabel).sorted(),
                evictedScopes: evictedScopes.map(Self.scopeDiagnosticLabel).sorted()
            ))
            if catalogInvalidationHistory.count > 64 {
                catalogInvalidationHistory.removeFirst(catalogInvalidationHistory.count - 64)
            }
        }

        func recordCatalogRebuild(
            filterMicroseconds: UInt64,
            sortMicroseconds: UInt64,
            fileSortMicroseconds: UInt64,
            folderSortMicroseconds: UInt64,
            sortResidualMicroseconds: UInt64,
            sortReconciliationDeltaMicroseconds: Int64,
            sortInvocationCount: Int,
            sortFileInputCount: Int,
            sortFolderInputCount: Int,
            materializationMicroseconds: UInt64,
            pathIndexKeyMicroseconds: UInt64,
            pathIndexConstructionMicroseconds: UInt64,
            compositionCacheResidualMicroseconds: UInt64,
            totalMicroseconds: UInt64,
            fileCount: Int,
            rootCount: Int
        ) {
            catalogRebuildCount += 1
            catalogRebuildFilterMicroseconds &+= filterMicroseconds
            catalogRebuildSortMicroseconds &+= sortMicroseconds
            catalogRebuildFileSortMicroseconds &+= fileSortMicroseconds
            catalogRebuildFolderSortMicroseconds &+= folderSortMicroseconds
            catalogRebuildSortResidualMicroseconds &+= sortResidualMicroseconds
            catalogRebuildSortReconciliationDeltaMicroseconds += sortReconciliationDeltaMicroseconds
            catalogRebuildSortInvocationCount += sortInvocationCount
            catalogRebuildSortFileInputCount += sortFileInputCount
            catalogRebuildSortFolderInputCount += sortFolderInputCount
            catalogRebuildMaterializationMicroseconds &+= materializationMicroseconds
            catalogRebuildPathIndexKeyMicroseconds &+= pathIndexKeyMicroseconds
            catalogRebuildPathIndexConstructionMicroseconds &+= pathIndexConstructionMicroseconds
            catalogRebuildCompositionCacheResidualMicroseconds &+= compositionCacheResidualMicroseconds
            catalogRebuildTotalMicroseconds &+= totalMicroseconds
            catalogRebuildLastFileCount = fileCount
            catalogRebuildLastRootCount = rootCount
        }

        func rootCatalogShardDebugSnapshot() -> RootCatalogShardDebugSnapshot {
            var trackedRootIDs = Set(rootStatesByID.keys)
            trackedRootIDs.formUnion(publishedRootCatalogShardsByRootID.keys)
            trackedRootIDs.formUnion(rootCatalogShardWeakReferencesByRootID.keys)

            let staleDiagnosticRootIDs = Set(rootCatalogShardBuildCountsByRootID.keys).subtracting(trackedRootIDs)
            for rootID in staleDiagnosticRootIDs {
                rootCatalogShardBuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFullPathIndexBuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardOverlayPathIndexBuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardPatchCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardAuthoritativeRebuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFallbackCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFallbackReasonCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFallbackLifetimeIDsByRootID.removeValue(forKey: rootID)
                rootCatalogShardBackstopCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardMaxLiveGenerationCountsByRootID.removeValue(forKey: rootID)
            }

            let roots = trackedRootIDs.sorted { $0.uuidString < $1.uuidString }.map { rootID in
                let liveShards = liveRootCatalogShards(rootID: rootID)
                let publishedShard = publishedRootCatalogShardsByRootID[rootID]
                let liveGenerations = liveShards.map(\.key.topologyGeneration).sorted()
                let retainedGenerations = liveShards.compactMap { shard -> UInt64? in
                    guard let publishedShard else { return shard.key.topologyGeneration }
                    return shard === publishedShard ? nil : shard.key.topologyGeneration
                }.sorted()
                let maxLiveCount = max(
                    rootCatalogShardMaxLiveGenerationCountsByRootID[rootID] ?? 0,
                    liveShards.count
                )
                rootCatalogShardMaxLiveGenerationCountsByRootID[rootID] = maxLiveCount
                let lifetimeID = publishedShard?.key.lifetimeID
                    ?? rootCatalogShardDeltaStatesByRootID[rootID]?.lifetimeID
                    ?? rootStatesByID[rootID]?.lifetimeID
                    ?? rootCatalogShardFallbackLifetimeIDsByRootID[rootID]
                    ?? liveShards.first?.key.lifetimeID
                if let lifetimeID {
                    resetRootCatalogShardFallbackDiagnosticsIfLifetimeChanged(
                        rootID: rootID,
                        lifetimeID: lifetimeID
                    )
                }
                return RootCatalogShardGenerationDebugSnapshot(
                    rootID: rootID,
                    lifetimeID: lifetimeID,
                    publishedTopologyGeneration: publishedShard?.key.topologyGeneration,
                    liveTopologyGenerations: liveGenerations,
                    retainedTopologyGenerations: retainedGenerations,
                    buildCount: rootCatalogShardBuildCountsByRootID[rootID] ?? 0,
                    pathIndexBuildCount: rootCatalogShardFullPathIndexBuildCountsByRootID[rootID] ?? 0,
                    overlayPathIndexBuildCount: rootCatalogShardOverlayPathIndexBuildCountsByRootID[rootID] ?? 0,
                    patchCount: rootCatalogShardPatchCountsByRootID[rootID] ?? 0,
                    authoritativeRebuildCount: rootCatalogShardAuthoritativeRebuildCountsByRootID[rootID] ?? 0,
                    fallbackCount: rootCatalogShardFallbackCountsByRootID[rootID] ?? 0,
                    fallbackReasonCounts: rootCatalogShardFallbackReasonCountsByRootID[rootID] ?? [:],
                    lastAppliedIndexGeneration: rootCatalogShardDeltaStatesByRootID[rootID]?.lastAppliedIndexGeneration,
                    deltaStateDirty: rootCatalogShardDeltaStatesByRootID[rootID]?.isDirty ?? false,
                    backstopCount: rootCatalogShardBackstopCountsByRootID[rootID] ?? 0,
                    maxLiveGenerationCount: maxLiveCount
                )
            }
            return RootCatalogShardDebugSnapshot(
                liveGenerationCapPerRoot: Self.maxLiveRootCatalogShardGenerationsPerRoot,
                maxPatchLogicalMutationCount: Self.maxRootCatalogShardPatchLogicalMutationCount,
                publishedShardCount: publishedRootCatalogShardsByRootID.count,
                totalBuildCount: rootCatalogShardBuildCountsByRootID.values.reduce(0, +),
                totalBackstopCount: rootCatalogShardBackstopCountsByRootID.values.reduce(0, +),
                singleShardCompositionReuseCount: rootCatalogShardSingleShardCompositionReuseCount,
                genericMergeElementVisitCount: rootCatalogShardGenericMergeElementVisitCount,
                shadowComparisonCount: rootCatalogShardShadowComparisonCount,
                shadowMismatchCount: rootCatalogShardShadowMismatchCount,
                lastShadowByteCount: rootCatalogShardLastShadowByteCount,
                roots: roots
            )
        }

        static func rootKindDiagnosticLabel(_ kind: WorkspaceRootKind) -> String {
            switch kind {
            case .primaryWorkspace: "primary_workspace"
            case .workspaceGitData: "workspace_git_data"
            case .supplementalSystem: "supplemental_system"
            case .sessionWorktree: "session_worktree"
            }
        }

        static func scopeDiagnosticLabel(_ scope: WorkspaceLookupRootScope) -> String {
            switch scope {
            case .visibleWorkspace:
                "visible_workspace"
            case .visibleWorkspacePlusGitData:
                "visible_workspace_plus_git_data"
            case .allLoaded:
                "all_loaded"
            case .allLoadedExcludingGitData:
                "all_loaded_excluding_git_data"
            case let .sessionBoundWorkspace(logicalRootPaths, physicalRootPaths):
                "session_bound_workspace(logical=\(logicalRootPaths.sorted().joined(separator: ","));physical=\(physicalRootPaths.sorted().joined(separator: ",")))"
            case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, _):
                "validated_session_bound_workspace(logical=\(canonicalRoots.map(\.standardizedFullPath).sorted().joined(separator: ","));physical=\(physicalRoots.map(\.standardizedFullPath).sorted().joined(separator: ",")))"
            }
        }

        static func debugElapsedMicroseconds(since start: UInt64, through end: UInt64) -> UInt64 {
            end >= start ? (end - start) / 1000 : 0
        }

        func scopedIngressBarrierDebugSnapshot(rootID: UUID) -> ScopedIngressBarrierDebugSnapshot {
            let now = debugNowNanoseconds()
            let state = scopedIngressBarrierFlightStatesByRootID[rootID]
            let active = state?.active.map { flight in
                ScopedIngressBarrierDebugSnapshot.Active(
                    targetWatcherWatermark: flight.target.watcherAcceptedWatermark.rawValue,
                    targetServicePublicationSequence: flight.target.acceptedServicePublicationSequence,
                    ageMilliseconds: Self.elapsedMilliseconds(
                        since: flight.startedAtNanoseconds,
                        now: now
                    )
                )
            }
            let pending = state?.pending.map { pending in
                ScopedIngressBarrierDebugSnapshot.Pending(
                    targetWatcherWatermark: pending.target.watcherAcceptedWatermark.rawValue,
                    targetServicePublicationSequence: pending.target.acceptedServicePublicationSequence,
                    ageMilliseconds: Self.elapsedMilliseconds(
                        since: pending.enqueuedAtNanoseconds,
                        now: now
                    )
                )
            }
            return ScopedIngressBarrierDebugSnapshot(
                launchCount: scopedIngressBarrierLaunchCountsByRootID[rootID] ?? 0,
                joinCount: scopedIngressBarrierJoinCountsByRootID[rootID] ?? 0,
                successorCount: scopedIngressBarrierSuccessorCountsByRootID[rootID] ?? 0,
                coalescedSuccessorCount: scopedIngressBarrierCoalescedSuccessorCountsByRootID[rootID] ?? 0,
                completionCount: scopedIngressBarrierCompletionCountsByRootID[rootID] ?? 0,
                noopCount: scopedIngressBarrierNoopCountsByRootID[rootID] ?? 0,
                totalWaitMilliseconds: scopedIngressBarrierTotalWaitMillisecondsByRootID[rootID] ?? 0,
                maxWaitMilliseconds: scopedIngressBarrierMaxWaitMillisecondsByRootID[rootID] ?? 0,
                active: active,
                pending: pending,
                lastCompleted: lastCompletedScopedIngressBarrierByRootID[rootID]
            )
        }

        func retainedReadSearchDiagnosticRootIDsForTesting() -> Set<UUID> {
            Set(scopedIngressBarrierLaunchCountsByRootID.keys)
                .union(scopedIngressBarrierJoinCountsByRootID.keys)
                .union(scopedIngressBarrierSuccessorCountsByRootID.keys)
                .union(scopedIngressBarrierCoalescedSuccessorCountsByRootID.keys)
                .union(scopedIngressBarrierCompletionCountsByRootID.keys)
                .union(scopedIngressBarrierNoopCountsByRootID.keys)
                .union(scopedIngressBarrierTotalWaitMillisecondsByRootID.keys)
                .union(scopedIngressBarrierMaxWaitMillisecondsByRootID.keys)
                .union(lastCompletedScopedIngressBarrierByRootID.keys)
                .union(publicationInvalidationHistoryByRootID.keys)
                .union(rootCrawlCountsByRootID.keys)
        }

        func recordScopedIngressBarrierCompletion(
            rootID: UUID,
            token: UInt64,
            target: ScopedIngressBarrierTarget,
            sample: WorkspaceIngressBarrierSample,
            startedAtNanoseconds: UInt64,
            completedAtNanoseconds: UInt64
        ) {
            guard rootStatesByID[rootID] != nil else { return }
            scopedIngressBarrierCompletionCountsByRootID[rootID, default: 0] += 1
            let durationMilliseconds = Self.elapsedMilliseconds(
                since: startedAtNanoseconds,
                now: completedAtNanoseconds
            )
            scopedIngressBarrierTotalWaitMillisecondsByRootID[rootID, default: 0] += durationMilliseconds
            scopedIngressBarrierMaxWaitMillisecondsByRootID[rootID] = max(
                scopedIngressBarrierMaxWaitMillisecondsByRootID[rootID] ?? 0,
                durationMilliseconds
            )
            guard token > (lastCompletedScopedIngressBarrierByRootID[rootID]?.token ?? 0) else { return }
            lastCompletedScopedIngressBarrierByRootID[rootID] = ScopedIngressBarrierDebugSnapshot.Completed(
                token: token,
                targetWatcherWatermark: target.watcherAcceptedWatermark.rawValue,
                targetServicePublicationSequence: target.acceptedServicePublicationSequence,
                publishedServicePublicationSequence: sample.publishedServicePublicationSequence,
                appliedServicePublicationSequence: sample.appliedServicePublicationSequence,
                appliedWatcherWatermark: sample.appliedWatcherWatermark,
                durationMilliseconds: durationMilliseconds
            )
        }

        func recordPublicationInvalidationDiagnostics(
            rootID: UUID,
            servicePublicationSequence: UInt64,
            watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark?,
            recorder: PublicationInvalidationRecorder
        ) {
            guard rootStatesByID[rootID] != nil else { return }
            let sample = makePublicationInvalidationDebugSample(
                servicePublicationSequence: servicePublicationSequence,
                watcherAcceptedWatermark: watcherAcceptedWatermark,
                recorder: recorder
            )
            var history = publicationInvalidationHistoryByRootID[rootID] ?? PublicationInvalidationHistoryState()
            history.totalObservedPublicationCount += 1
            history.samples.append(sample)
            if history.samples.count > Self.publicationInvalidationSampleLimit {
                history.samples.removeFirst(history.samples.count - Self.publicationInvalidationSampleLimit)
            }
            publicationInvalidationHistoryByRootID[rootID] = history
        }

        func makePublicationInvalidationDebugSample(
            servicePublicationSequence: UInt64,
            watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark?,
            recorder: PublicationInvalidationRecorder
        ) -> PublicationInvalidationDebugSample {
            PublicationInvalidationDebugSample(
                servicePublicationSequence: servicePublicationSequence,
                watcherAcceptedWatermark: watcherAcceptedWatermark?.rawValue,
                preparedDeltaCount: recorder.preparedDeltaCount,
                topologyInvalidationCount: recorder.topologyInvalidationCount,
                catalogGenerationAdvanceCount: recorder.catalogGenerationAdvanceCount,
                searchCatalogCacheClearCount: recorder.searchCatalogCacheClearCount,
                pathWorkerInvalidationRequestCount: recorder.pathWorkerInvalidationRequestCount,
                contentInvalidationCount: recorder.contentInvalidationCount,
                distinctContentKeyCount: recorder.distinctContentKeys.count,
                decodedCacheInvalidationRequestCount: recorder.decodedCacheInvalidationRequestCount,
                codemapInvalidationRequestCount: recorder.codemapInvalidationRequestCount,
                appliedIndexEventYieldCount: recorder.appliedIndexEventYieldCount
            )
        }

        static func elapsedMilliseconds(since start: UInt64, now: UInt64) -> UInt64 {
            guard now >= start else { return 0 }
            return (now - start) / 1_000_000
        }

        func searchDecodedContentCacheSnapshotForTesting() async -> WorkspaceSearchDecodedContentCache.Snapshot {
            await searchDecodedContentCache.snapshotForTesting()
        }

        func interactiveReadCacheSnapshotForTesting() async -> WorkspaceInteractiveReadCache.Snapshot {
            await interactiveReadCache.snapshotForTesting()
        }

        package func searchLaneSnapshotForTesting() async -> StoreBackedWorkspaceSearchLane.Snapshot {
            await storeBackedSearchLane.snapshotForTesting()
        }

        package func configureSearchLaneForTesting(
            _ configuration: StoreBackedWorkspaceSearchLane.Configuration
        ) async -> StoreBackedWorkspaceSearchLane.DebugConfigurationUpdateResult {
            await storeBackedSearchLane.configureForTesting(configuration)
        }

        func resetSearchLaneConfigurationForTesting() async -> StoreBackedWorkspaceSearchLane.DebugConfigurationUpdateResult {
            await storeBackedSearchLane.resetConfigurationForTesting()
        }

        func setSearchLanePermitAcquiredHandlerForTesting(
            _ handler: (@Sendable () async -> Void)?
        ) async {
            await storeBackedSearchLane.setPermitAcquiredHandlerForTesting(handler)
        }

        func setStoreEditDeferredPublicationDidRegisterHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            storeEditDeferredPublicationDidRegisterHandler = handler
        }

        func setCreateFilePostDiskWriteHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async throws -> Void)?
        ) {
            createFilePostDiskWriteHandlerForTesting = handler
        }

        func setSearchContentReadChunkHandlerForTesting(
            rootID: UUID,
            _ handler: (@Sendable (String) async -> Void)?
        ) async throws {
            let state = try state(for: rootID)
            await state.service.setContentReadChunkHandlerForTesting(handler)
        }

        func resetSearchContentFingerprintRequestCountForTesting(rootID: UUID) async throws {
            let state = try state(for: rootID)
            await state.service.resetContentFingerprintRequestCountForTesting()
        }

        func searchContentFingerprintRequestCountForTesting(rootID: UUID) async throws -> Int {
            let state = try state(for: rootID)
            return await state.service.contentFingerprintRequestCountSnapshotForTesting()
        }

        func setCachedSearchContentWatcherActiveOverrideForTesting(
            rootID: UUID,
            _ isActive: Bool?
        ) async throws {
            let state = try state(for: rootID)
            await state.service.setCachedSearchContentWatcherActiveOverrideForTesting(isActive)
        }
    #endif
}
