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
    func resolveCodemapEligibility(
        authority: CodemapRootAuthority
    ) async -> CodemapEligibilityResolution {
        if let completed = codemapCompletedEligibilityByRootEpoch[authority.rootEpoch],
           completed.authority == authority,
           codemapPreflightAuthorityIsCurrent(authority)
        {
            if let proof = completed.result.evidence?.filesystemProof {
                // Positive evidence is only reusable while it is still current.
                if case let .current(currentProof) = codemapLocalGitClassificationProbe.refresh(proof) {
                    return .eligible(.filesystem(currentProof))
                }
                codemapCompletedEligibilityByRootEpoch.removeValue(forKey: authority.rootEpoch)
                filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: authority.rootEpoch)
            } else {
                return completed.result
            }
        }
        if let cached = filesystemCodemapEvidenceByRootEpoch[authority.rootEpoch] {
            guard cached.standardizedRootPath == authority.standardizedRootPath,
                  codemapPreflightAuthorityIsCurrent(authority)
            else {
                filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: authority.rootEpoch)
                return .stale
            }
            if case let .current(currentProof) = codemapLocalGitClassificationProbe.refresh(cached.proof) {
                filesystemCodemapEvidenceByRootEpoch[authority.rootEpoch] = .init(
                    standardizedRootPath: cached.standardizedRootPath,
                    proof: currentProof
                )
                return .eligible(.filesystem(currentProof))
            }
            filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: authority.rootEpoch)
        }

        let flight: CodemapEligibilityFlight
        if let existing = codemapEligibilityFlightsByRootEpoch[authority.rootEpoch],
           existing.authority == authority
        {
            flight = existing
        } else {
            let id = UUID()
            let task = Task { [weak self] in
                guard let self else { return CodemapEligibilityResolution.cancelled }
                return await performCodemapEligibility(authority: authority)
            }
            flight = CodemapEligibilityFlight(id: id, authority: authority, task: task)
            codemapEligibilityFlightsByRootEpoch[authority.rootEpoch] = flight
        }

        let resolved = await flight.task.value
        let filesystemOptOut = !nonGitCodeMapsEnabled && resolved.evidence?.filesystemProof != nil
        let result: CodemapEligibilityResolution = if filesystemOptOut {
            .terminal(.nonGit)
        } else {
            resolved
        }
        if codemapEligibilityFlightsByRootEpoch[authority.rootEpoch]?.id == flight.id {
            codemapEligibilityFlightsByRootEpoch.removeValue(forKey: authority.rootEpoch)
        }
        switch result {
        case .eligible, .terminal:
            if codemapPreflightAuthorityIsCurrent(authority) {
                codemapCompletedEligibilityByRootEpoch[authority.rootEpoch] = .init(
                    authority: authority,
                    result: result
                )
            }
        case .transient, .stale, .cancelled:
            break
        }
        if let proof = result.evidence?.filesystemProof,
           codemapPreflightAuthorityIsCurrent(authority)
        {
            filesystemCodemapEvidenceByRootEpoch[authority.rootEpoch] = .init(
                standardizedRootPath: authority.standardizedRootPath,
                proof: proof
            )
        }
        return result
    }

    func cachedCodemapEligibility(
        authority: CodemapRootAuthority
    ) -> CodemapEligibilityResolution? {
        guard let session = codemapSessionsByRootEpoch[authority.rootEpoch],
              session.authority == authority
        else { return nil }
        if case .ready? = session.setupDisposition, session.engine != nil {
            guard let evidence = session.eligibilityEvidence else { return nil }
            // A ready session is not permission to skip root currentness: filesystem evidence is
            // revalidated here too, and a stale proof falls through to a full resolution.
            guard let proof = evidence.filesystemProof else { return .eligible(evidence) }
            guard case let .current(currentProof) =
                codemapLocalGitClassificationProbe.refresh(proof)
            else { return nil }
            return .eligible(.filesystem(currentProof))
        }
        if case let .unavailable(reason)? = session.setupDisposition {
            switch reason {
            case let .rootTerminal(reason):
                return .terminal(reason)
            case let .rootTransient(reason):
                return .transient(reason)
            default:
                return nil
            }
        }
        return nil
    }

    func performCodemapEligibility(
        authority: CodemapRootAuthority
    ) async -> CodemapEligibilityResolution {
        // The local proof opens its root with O_NOFOLLOW. Classify the physical directory,
        // while retaining the loaded alias in catalog identities for binding checks.
        let rootURL = URL(fileURLWithPath: authority.standardizedRootPath, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        let local = await codemapLocalGitClassificationProbe.resolve(rootURL)
        guard !Task.isCancelled else { return .cancelled }
        guard codemapPreflightAuthorityIsCurrent(authority) else { return .stale }
        if case let .definitelyNonGit(proof) = local,
           case let .current(currentProof) = codemapLocalGitClassificationProbe.refresh(proof)
        {
            return nonGitCodeMapsEnabled ? .eligible(.filesystem(currentProof)) : .terminal(.nonGit)
        }
        guard !Task.isCancelled else { return .cancelled }
        guard codemapPreflightAuthorityIsCurrent(authority) else { return .stale }
        let result = await codemapGitEligibilityProbe.resolve(rootURL)
        guard !Task.isCancelled else { return .cancelled }
        guard codemapPreflightAuthorityIsCurrent(authority) else { return .stale }
        switch result {
        case .eligible:
            return .eligible(.gitPreflightPassed)
        case let .terminalUnavailable(reason):
            guard reason == .nonGit else { return .terminal(reason) }
            // Git preflight reporting non-Git is not a final answer. Either a fresh definite proof
            // admits the root, or this stays transient and goes through existing retry/exhaustion.
            let retry = await codemapLocalGitClassificationProbe.resolve(rootURL)
            guard !Task.isCancelled else { return .cancelled }
            guard codemapPreflightAuthorityIsCurrent(authority) else { return .stale }
            guard case let .definitelyNonGit(proof) = retry,
                  case let .current(currentProof) = codemapLocalGitClassificationProbe.refresh(proof)
            else { return .transient(.repositoryChanging) }
            return nonGitCodeMapsEnabled ? .eligible(.filesystem(currentProof)) : .terminal(.nonGit)
        case let .transientUnavailable(reason):
            return .transient(reason)
        }
    }

    /// Terminal setup disposition for a root, or nil while it is merely pending or retryable.
    func codemapTerminalSetupUnavailableReason(
        rootEpoch: WorkspaceCodemapRootEpoch
    ) -> WorkspaceCodemapArtifactDemandUnavailableReason? {
        guard case let .unavailable(reason)? =
            codemapSessionsByRootEpoch[rootEpoch]?.setupDisposition,
            codemapUnavailableIsStable(reason)
        else { return nil }
        return reason
    }

    /// Accepts the engine's routed report that the root authority behind one registration is no
    /// longer current.
    ///
    /// The engine has already prevented further serving and late publication. This installs the
    /// existing mutation fence and lets the existing cleanup flight own draining and re-resolution;
    /// it must never await the reporting worker's own drain.
    func acceptCodemapRootAuthorityInvalidation(
        registration: WorkspaceCodemapBindingRootRegistration,
        authority: CodemapRootAuthority
    ) {
        // Same-epoch authority replacement reuses the root epoch, so an epoch-keyed route lookup
        // can deliver a delayed report to the registration that already replaced the reporting one.
        // The report therefore has to name its originating registration, and this closure's
        // captured setup authority is what it is checked against: a replacement always carries
        // strictly newer catalog and ingress generations, so a foreign report cannot match.
        let rootEpoch = authority.rootEpoch
        guard codemapSetupRegistration(for: authority) == registration,
              let session = codemapSessionsByRootEpoch[rootEpoch],
              session.authority == authority,
              session.engine != nil,
              codemapAuthorityIsCurrent(authority)
        else { return }
        // Detach installs the existing mutation fence and hands draining plus same-epoch
        // replacement registration to the cleanup flight. Deliberately not awaited: the reporting
        // worker must never wait on its own drain.
        let cleanup = detachCodemapSession(
            rootEpoch: rootEpoch,
            invalidationCommands: [.repositoryAuthority]
        )
        // A revoked root authority means the physical binding moved, so the loaded catalog can no
        // longer be trusted to describe what is on disk. Recovery reconciles it first and only then
        // releases the replacement graph build; rebuilding from the retired inventory would map
        // files that are gone and omit files that are newly present. Deliberately not awaited: the
        // reporting worker must never wait on its own drain.
        beginCodemapRootAuthorityRecovery(authority: authority, predecessorCleanup: cleanup)
    }

    /// Registers the recovery that follows an accepted root-authority invalidation.
    ///
    /// The flight is owned like the other per-root-epoch codemap flights: a later
    /// `detachCodemapSession` cancels it and drains it as predecessor work, and while it is
    /// registered no replacement graph build can be scheduled for this root epoch. It is created
    /// after the detach above so the detach that produced it cannot cancel it, and it carries that
    /// detach's cleanup as its captured predecessor.
    func beginCodemapRootAuthorityRecovery(
        authority: CodemapRootAuthority,
        predecessorCleanup: CodemapCleanupFlight?
    ) {
        let rootEpoch = authority.rootEpoch
        // Installed before the flight and independently of it: the requirement is what keeps the
        // barrier closed if this task is cancelled or its retries exhaust, and it is idempotent so
        // a restart joins an already running recovery instead of duplicating the obligation.
        codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch] = CodemapCatalogRecoveryRequirement(
            authority: authority
        )
        guard codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch] == nil else { return }
        let flightID = UUID()
        let predecessorCleanupTask = predecessorCleanup?.task
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await recoverCodemapRootAfterAuthorityReplacement(
                rootEpoch: rootEpoch,
                flightID: flightID,
                predecessorCleanupTask: predecessorCleanupTask
            )
        }
        codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch] = CodemapRootAuthorityRecoveryFlight(
            id: flightID,
            rootEpoch: rootEpoch,
            authority: authority,
            task: task
        )
        publishCodemapRootStatusesIfChanged()
    }

    /// Registration value `performCodemapSetup` hands to the engine for one setup authority.
    func codemapSetupRegistration(
        for authority: CodemapRootAuthority
    ) -> WorkspaceCodemapBindingRootRegistration {
        WorkspaceCodemapBindingRootRegistration(
            rootID: authority.rootEpoch.rootID,
            rootLifetimeID: authority.rootEpoch.rootLifetimeID,
            loadedRootURL: URL(fileURLWithPath: authority.standardizedRootPath, isDirectory: true),
            catalogGeneration: authority.catalogGeneration,
            ingressGeneration: authority.ingressGeneration
        )
    }

    /// Reconciles the physical catalog after a root binding change, then releases the replacement
    /// graph build.
    ///
    /// This reuses the same store-owned catalog reconciliation the checkout-authority refresh runs
    /// after its fence, so it applies through the ordinary delta ingress whether or not a watcher
    /// is attached. It deliberately runs outside the cleanup flight: a path fence taken during
    /// reconciliation waits on any registered cleanup flight, so reconciling from inside one would
    /// make each side wait for the other. The replacement build is released here rather than by the
    /// cleanup flight so the reconciled catalog is in place before graph work enumerates it.
    func recoverCodemapRootAfterAuthorityReplacement(
        rootEpoch: WorkspaceCodemapRootEpoch,
        flightID: UUID,
        predecessorCleanupTask: Task<Void, Never>?
    ) async {
        guard rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID else {
            finishCodemapRootAuthorityRecovery(
                rootEpoch: rootEpoch,
                flightID: flightID,
                didReconcile: false
            )
            return
        }
        // Deliberately the cleanup captured when this recovery was created, not whichever flight is
        // registered by the time it starts. Recovery must not begin before its own detach has
        // drained, but a later detach cancels this recovery and drains it as predecessor work:
        // waiting on the flight registered at that point would be waiting on a cleanup that is
        // waiting for this task. Nothing created before this task can depend on it, so waiting on
        // the captured predecessor is acyclic by construction.
        if let predecessorCleanupTask {
            await predecessorCleanupTask.value
        }
        var attempt = 0
        while true {
            // Ownership is checked with cancellation and lifetime: a detach removes this flight
            // before cancelling it, so a recovery that is no longer the registered one must not
            // reconcile an epoch that has been handed to a cleanup flight or to a newer recovery.
            guard !Task.isCancelled,
                  codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch]?.id == flightID,
                  rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
            else {
                finishCodemapRootAuthorityRecovery(
                    rootEpoch: rootEpoch,
                    flightID: flightID,
                    didReconcile: false
                )
                return
            }
            if await applyCodemapRecoveryReconciliation(rootEpoch: rootEpoch, flightID: flightID) {
                finishCodemapRootAuthorityRecovery(
                    rootEpoch: rootEpoch,
                    flightID: flightID,
                    didReconcile: true
                )
                return
            }
            attempt += 1
            // Fast retries first, then the slow schedule from this same flight. The requirement is
            // reported as stopped meanwhile, but it stays registered: it is what keeps setup, demand
            // and every build route from enumerating the retired inventory. Only a successful scan,
            // or the unload that ends the epoch, discharges it.
            guard attempt <= codemapGraphIndexBuildRetryPolicy.maximumRetryCount else {
                // A superseded scan must not mark its replacement as exhausted.
                guard codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch]?.id == flightID else {
                    continue
                }
                let slowAttempt = attempt - codemapGraphIndexBuildRetryPolicy.maximumRetryCount
                let schedule = codemapGraphIndexBuildRetryPolicy.slowRetry
                let delay = schedule.delayNanoseconds(forAttempt: slowAttempt)
                let (deadline, overflow) = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
                    .addingReportingOverflow(delay)
                codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch]?.retryExhausted = true
                codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch]?.nextRetryUptimeNanoseconds =
                    overflow ? .max : deadline
                logCodemapSetupStop(
                    rootEpoch: rootEpoch,
                    failure: .init(.catalogReconciliationFailed),
                    attempts: attempt
                )
                publishCodemapRootStatusesIfChanged()
                // Cancellation ends the sleep early; the checks at the top of the loop act on it.
                try? await schedule.sleep(delay)
                continue
            }
            try? await codemapGraphIndexBuildRetryPolicy.sleep(
                codemapGraphIndexBuildRetryPolicy.backoffNanoseconds(forAttempt: attempt)
            )
        }
    }

    /// Runs one reconciliation attempt as the recovery's own catalog application.
    ///
    /// The task-local identity is what lets `codemapRecoveryOwnsCatalogApplication` recognise the
    /// resulting deltas as belonging to this recovery rather than to an external mutation that
    /// happens to interleave while the disk scan is suspended.
    func applyCodemapRecoveryReconciliation(
        rootEpoch: WorkspaceCodemapRootEpoch,
        flightID: UUID
    ) async -> Bool {
        await Self.activeCodemapRecoveryApplicationTaskLocal.withValue(
            CodemapRecoveryApplication(rootEpoch: rootEpoch, flightID: flightID)
        ) {
            await performLoadedRootCatalogReconciliation(rootID: rootEpoch.rootID).succeeded
        }
    }

    /// Retires the recovery task, and on a successful scan discharges its requirement and releases
    /// the replacement graph build.
    ///
    /// A revoked root authority leaves no launch behind, so the replacement authority needs the
    /// same reschedule that path and root mutation fences perform. Without it the root would
    /// re-register and issue a newer authority but never rebuild its selection graph. Both the
    /// requirement and the flight are retired before that reschedule, because both are fences the
    /// schedule check honours. A cancelled, superseded or exhausted recovery retires only the task:
    /// its requirement stays, so nothing is admitted until some later recovery actually reconciles.
    func finishCodemapRootAuthorityRecovery(
        rootEpoch: WorkspaceCodemapRootEpoch,
        flightID: UUID,
        didReconcile: Bool
    ) {
        guard codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch]?.id == flightID else { return }
        defer { publishCodemapRootStatusesIfChanged() }
        codemapRootAuthorityRecoveryFlightsByRootEpoch.removeValue(forKey: rootEpoch)
        guard didReconcile else { return }
        codemapCatalogRecoveryRequirementsByRootEpoch.removeValue(forKey: rootEpoch)
        guard rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID else { return }
        codemapGraphIndexBuildReschedulePendingRootEpochs.insert(rootEpoch)
        schedulePendingCodemapGraphIndexBuildIfFullyUnfenced(rootEpoch: rootEpoch)
    }

    /// Restarts an authority recovery whose task was cancelled or exhausted while its catalog
    /// requirement is still outstanding.
    ///
    /// A running recovery is joined rather than replaced, and the barrier is never opened here: the
    /// requirement stays registered until the restarted scan succeeds, so callers that follow this
    /// with a schedule request still schedule nothing until then.
    func restartCodemapCatalogRecoveryIfPending(rootEpoch: WorkspaceCodemapRootEpoch) {
        guard let requirement = codemapCatalogRecoveryRequirementsByRootEpoch[rootEpoch],
              codemapRootAuthorityRecoveryFlightsByRootEpoch[rootEpoch] == nil,
              !codemapGenerationIsSuspended(rootEpoch: rootEpoch),
              rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID
        else { return }
        beginCodemapRootAuthorityRecovery(
            authority: requirement.authority,
            predecessorCleanup: codemapCleanupFlightsByRootID[rootEpoch.rootID]
        )
    }

    func installCodemapTerminalSetupDisposition(
        _ disposition: WorkspaceCodemapArtifactDemandUnavailableReason,
        authority: CodemapRootAuthority
    ) {
        guard codemapPreflightAuthorityIsCurrent(authority) else { return }
        codemapCompletedEligibilityByRootEpoch.removeValue(forKey: authority.rootEpoch)
        if var session = codemapSessionsByRootEpoch[authority.rootEpoch] {
            guard session.authority == authority,
                  session.setupTask == nil,
                  session.setupDisposition == nil
            else { return }
            session.setupDisposition = .unavailable(disposition)
            codemapSessionsByRootEpoch[authority.rootEpoch] = session
        } else {
            var session = CodemapRootSession(authority: authority)
            session.setupDisposition = .unavailable(disposition)
            codemapSessionsByRootEpoch[authority.rootEpoch] = session
        }
    }

    func ensureCodemapSetupTask(
        authority: CodemapRootAuthority,
        evidence: WorkspaceCodemapRootEligibilityEvidence?
    ) -> Task<CodemapSetupDisposition, Never>? {
        guard !codemapGenerationIsSuspended(rootEpoch: authority.rootEpoch),
              !codemapRootWorkIsFenced(rootEpoch: authority.rootEpoch),
              codemapPreflightAuthorityIsCurrent(authority)
        else { return nil }
        codemapCompletedEligibilityByRootEpoch.removeValue(forKey: authority.rootEpoch)
        if let existing = codemapSessionsByRootEpoch[authority.rootEpoch] {
            guard existing.authority == authority else { return nil }
            if let evidence, existing.setupTask == nil, existing.setupDisposition == nil {
                codemapSessionsByRootEpoch[authority.rootEpoch]?.eligibilityEvidence = evidence
            }
            if let setupTask = existing.setupTask { return setupTask }
            if let disposition = existing.setupDisposition {
                return Task { disposition }
            }
        } else {
            var session = CodemapRootSession(authority: authority)
            session.eligibilityEvidence = evidence
            codemapSessionsByRootEpoch[authority.rootEpoch] = session
        }
        let setupEvidence = codemapSessionsByRootEpoch[authority.rootEpoch]?.eligibilityEvidence
        #if DEBUG
            codemapSetupTaskCreationCountForTesting += 1
        #endif
        let setupTask = Task { [weak self] in
            guard let self else {
                return CodemapSetupDisposition.unavailable(.cancelled)
            }
            return await performCodemapSetup(authority: authority, evidence: setupEvidence)
        }
        codemapSessionsByRootEpoch[authority.rootEpoch]?.setupTask = setupTask
        return setupTask
    }

    func codemapGraphIndexBuildLaunchIsCurrent(
        launchID: UUID,
        authority: CodemapRootAuthority
    ) -> Bool {
        guard let launch = codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch],
              launch.id == launchID,
              launch.authority == authority,
              !codemapGenerationIsSuspended(rootEpoch: authority.rootEpoch),
              codemapPreflightAuthorityIsCurrent(authority)
        else { return false }
        return true
    }

    func updateCodemapGraphIndexBuildLaunchPhase(
        _ phase: WorkspaceCodemapGraphIndexLaunchPhase,
        launchID: UUID,
        authority: CodemapRootAuthority,
        uptimeNanoseconds: UInt64? = nil
    ) {
        guard var launch = codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch],
              launch.id == launchID,
              launch.authority == authority
        else { return }
        launch.phase = phase
        launch.phaseEnteredUptimeNanoseconds = uptimeNanoseconds
            ?? codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
        codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch] = launch
        publishCodemapRootStatusesIfChanged()
    }

    func finishCodemapGraphIndexBuildLaunch(
        launchID: UUID,
        authority: CodemapRootAuthority,
        phase: WorkspaceCodemapGraphIndexLaunchPhase
    ) {
        guard var launch = codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch],
              launch.id == launchID,
              launch.authority == authority
        else { return }
        launch.phase = phase
        launch.task = nil
        launch.phaseEnteredUptimeNanoseconds = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
        codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch] = launch
        publishCodemapRootStatusesIfChanged()
        if phase == .cancelled || phase == .superseded {
            recordCodemapGraphIndexBuildStoreEvent(
                phase == .cancelled ? .cancelled : .superseded,
                rootEpoch: authority.rootEpoch,
                phase: phase
            )
        }
    }

    func codemapSetupDispositionIsRetryable(
        _ disposition: CodemapSetupDisposition
    ) -> Bool {
        guard case let .unavailable(reason) = disposition else { return false }
        return !codemapUnavailableIsStable(reason)
    }

    /// The reason a setup failure may be retried, or nil when the disposition is not retryable.
    func codemapRetryableSetupFailure(
        _ disposition: CodemapSetupDisposition
    ) -> WorkspaceCodemapGraphIndexFailure? {
        guard case let .unavailable(reason) = disposition,
              codemapSetupDispositionIsRetryable(disposition)
        else { return nil }
        return .init(.init(reason))
    }

    func scheduleCodemapGraphIndexBuildRetry(
        launchID: UUID,
        authority: CodemapRootAuthority,
        failure: WorkspaceCodemapGraphIndexFailure
    ) {
        guard !codemapGenerationIsSuspended(rootEpoch: authority.rootEpoch),
              let launch = codemapGraphIndexBuildLaunchesByRootEpoch[authority.rootEpoch],
              launch.id == launchID,
              launch.authority == authority,
              launch.phase == .transientRetry,
              codemapPreflightAuthorityIsCurrent(authority),
              codemapGraphIndexBuildRetriesByRootEpoch[authority.rootEpoch] == nil
        else { return }
        let attempt = launch.retryAttempt + 1
        guard attempt <= codemapGraphIndexBuildRetryPolicy.maximumRetryCount else {
            let exhaustionUptimeNanoseconds = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
            armCodemapSlowSetupRetry(
                rootEpoch: authority.rootEpoch,
                attempt: attempt,
                slowRetryAttempt: launch.slowRetryAttempt + 1,
                failure: failure
            )
            logCodemapSetupStop(rootEpoch: authority.rootEpoch, failure: failure, attempts: attempt)
            updateCodemapGraphIndexBuildLaunchPhase(
                .retryExhausted,
                launchID: launchID,
                authority: authority,
                uptimeNanoseconds: exhaustionUptimeNanoseconds
            )
            recordCodemapGraphIndexBuildStoreEvent(
                .retryExhausted,
                rootEpoch: authority.rootEpoch,
                phase: .retryExhausted
            )
            return
        }
        let delay = codemapGraphIndexBuildRetryPolicy.backoffNanoseconds(forAttempt: attempt)
        let now = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
        let (candidateDeadline, overflow) = now.addingReportingOverflow(delay)
        let deadline = overflow ? UInt64.max : candidateDeadline
        let retryID = UUID()
        let sleep = codemapGraphIndexBuildRetryPolicy.sleep
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard let self else { return }
            await performCodemapGraphIndexBuildRetry(
                retryID: retryID,
                authority: authority,
                attempt: attempt,
                deadlineNanoseconds: deadline
            )
        }
        codemapGraphIndexBuildRetriesByRootEpoch[authority.rootEpoch] = .init(
            id: retryID,
            authority: authority,
            attempt: attempt,
            deadlineNanoseconds: deadline,
            task: task
        )
        recordCodemapGraphIndexBuildStoreEvent(
            .retryScheduled,
            rootEpoch: authority.rootEpoch,
            phase: .transientRetry
        )
    }

    /// Records that setup stopped and starts the single timer that will try it again.
    ///
    /// - Parameter existingDeadline: the deadline to keep when an armed timer is only being carried
    ///   over. Restarting its full delay would let frequent demands postpone the retry forever.
    func armCodemapSlowSetupRetry(
        rootEpoch: WorkspaceCodemapRootEpoch,
        attempt: Int,
        slowRetryAttempt: Int,
        failure: WorkspaceCodemapGraphIndexFailure,
        existingDeadline: UInt64? = nil
    ) {
        clearCodemapRetryExhaustion(rootEpoch: rootEpoch)
        let schedule = codemapGraphIndexBuildRetryPolicy.slowRetry
        let now = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
        let delay = existingDeadline.map { $0 - min($0, now) }
            ?? schedule.delayNanoseconds(forAttempt: slowRetryAttempt)
        let (deadline, overflow) = now.addingReportingOverflow(delay)
        let id = UUID()
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            do { try await schedule.sleep(delay) } catch { return }
            await self?.performCodemapSlowSetupRetry(id: id, rootEpoch: rootEpoch)
        }
        codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch] = CodemapGraphIndexRetryExhaustion(
            id: id,
            attempt: attempt,
            slowRetryAttempt: slowRetryAttempt,
            uptimeNanoseconds: now,
            nextRetryUptimeNanoseconds: overflow ? .max : deadline,
            failure: failure,
            slowRetryTask: task
        )
    }

    /// Every route that replaces, detaches, pauses or unloads a stopped setup ends its timer here.
    func clearCodemapRetryExhaustion(rootEpoch: WorkspaceCodemapRootEpoch) {
        codemapGraphIndexRetryExhaustionByRootEpoch.removeValue(forKey: rootEpoch)?.slowRetryTask.cancel()
    }

    func performCodemapSlowSetupRetry(id: UUID, rootEpoch: WorkspaceCodemapRootEpoch) async {
        guard !Task.isCancelled,
              let stopped = codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch],
              stopped.id == id,
              rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID,
              !codemapGenerationIsSuspended(rootEpoch: rootEpoch)
        else { return }
        // Not cancelled: this is the timer's own task. From here the ordinary launch owns the root.
        codemapGraphIndexRetryExhaustionByRootEpoch.removeValue(forKey: rootEpoch)
        await restartCodemapIndexSetup(
            rootEpoch: rootEpoch,
            retryAttempt: codemapGraphIndexBuildRetryPolicy.maximumRetryCount,
            slowRetryAttempt: stopped.slowRetryAttempt
        )
    }

    /// Setup owns this retry even if it created an engine before registration failed.
    /// A file request may already have detached the failed session. Drain its cleanup too.
    func restartCodemapIndexSetup(
        rootEpoch: WorkspaceCodemapRootEpoch,
        retryAttempt: Int = 0,
        slowRetryAttempt: Int = 0
    ) async {
        if codemapGraphIndexBuildLaunchesByRootEpoch[rootEpoch]?.phase == .retryExhausted {
            codemapGraphIndexBuildLaunchesByRootEpoch.removeValue(forKey: rootEpoch)
        }
        if let disposition = codemapSessionsByRootEpoch[rootEpoch]?.setupDisposition,
           codemapSetupDispositionIsRetryable(disposition)
        {
            _ = detachCodemapSession(rootEpoch: rootEpoch)
        }
        while rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID,
              let cleanup = codemapCleanupFlightsByRootID[rootEpoch.rootID]
        {
            await cleanup.task.value
        }
        guard rootStatesByID[rootEpoch.rootID]?.lifetimeID == rootEpoch.rootLifetimeID,
              !codemapGenerationIsSuspended(rootEpoch: rootEpoch)
        else { return }
        if codemapRootWorkIsFenced(rootEpoch: rootEpoch) {
            codemapGraphIndexBuildReschedulePendingRootEpochs.insert(rootEpoch)
            return
        }
        scheduleCodemapGraphIndexBuildAfterRootReady(
            rootEpoch: rootEpoch,
            retryAttempt: retryAttempt,
            slowRetryAttempt: slowRetryAttempt
        )
    }

    func performCodemapGraphIndexBuildRetry(
        retryID: UUID,
        authority: CodemapRootAuthority,
        attempt: Int,
        deadlineNanoseconds: UInt64
    ) async {
        guard let retry = codemapGraphIndexBuildRetriesByRootEpoch[authority.rootEpoch],
              retry.id == retryID,
              retry.authority == authority,
              retry.attempt == attempt,
              retry.deadlineNanoseconds == deadlineNanoseconds
        else { return }
        codemapGraphIndexBuildRetriesByRootEpoch.removeValue(forKey: authority.rootEpoch)
        guard !Task.isCancelled,
              !codemapGenerationIsSuspended(rootEpoch: authority.rootEpoch),
              codemapGraphIndexBuildRetryPolicy.nowNanoseconds() >= deadlineNanoseconds,
              codemapPreflightAuthorityIsCurrent(authority)
        else { return }
        recordCodemapGraphIndexBuildStoreEvent(
            .retryStarted,
            rootEpoch: authority.rootEpoch,
            phase: .transientRetry
        )

        await restartCodemapIndexSetup(rootEpoch: authority.rootEpoch, retryAttempt: attempt)
    }

    func requestCodemapArtifact(
        forFileID fileID: UUID,
        priority: CodeMapArtifactBuildPriority = .demand
    ) async -> WorkspaceCodemapArtifactDemandResult {
        await requestCodemapArtifactWithOwnership(forFileID: fileID, priority: priority).result
    }

    func requestCodemapArtifactWithOwnership(
        forFileID fileID: UUID,
        priority: CodeMapArtifactBuildPriority = .demand
    ) async -> WorkspaceCodemapArtifactDemandOwnedResult {
        #if DEBUG
            codemapArtifactDemandRequestCountForTesting += 1
        #endif
        guard let file = filesByID[fileID] else {
            return .init(result: .unavailable(.fileNotCataloged), ownership: .notAcquired)
        }
        guard let state = rootStatesByID[file.rootID] else {
            return .init(result: .unavailable(.rootNotLoaded), ownership: .notAcquired)
        }
        guard state.fileIDsByRelativePath[file.standardizedRelativePath] == file.id,
              filesByID[file.id] == file
        else {
            return .init(result: .unavailable(.fileNotCataloged), ownership: .notAcquired)
        }

        let fileExtension = (file.name as NSString).pathExtension
        guard let language = SyntaxManager.shared.language(forFileExtension: fileExtension),
              SyntaxManager.supportsCodeMap(fileExtension: fileExtension)
        else {
            return .init(result: .unavailable(.unsupportedFileType), ownership: .notAcquired)
        }
        guard let identity = WorkspaceCodemapArtifactBindingIdentity(
            rootID: file.rootID,
            rootLifetimeID: state.lifetimeID,
            fileID: file.id,
            standardizedRootPath: state.root.standardizedFullPath,
            standardizedRelativePath: file.standardizedRelativePath,
            standardizedFullPath: file.standardizedFullPath
        ) else {
            return .init(result: .unavailable(.staleCurrentness), ownership: .notAcquired)
        }

        let rootEpoch = WorkspaceCodemapRootEpoch(
            rootID: file.rootID,
            rootLifetimeID: state.lifetimeID
        )
        if codemapGenerationIsSuspended(rootEpoch: rootEpoch) {
            return .init(result: .unavailable(.cancelled), ownership: .notAcquired)
        }
        if codemapRootWorkIsFenced(rootEpoch: rootEpoch) ||
            codemapPathIsFenced(rootEpoch: rootEpoch, relativePath: file.standardizedRelativePath)
        {
            return .init(result: .unavailable(.busy(retryAfterMilliseconds: nil)), ownership: .notAcquired)
        }

        guard let authority = currentCodemapAuthority(rootEpoch: rootEpoch) else {
            return .init(result: .unavailable(.staleCurrentness), ownership: .notAcquired)
        }
        if let retry = codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch],
           retry.authority == authority
        {
            let now = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
            let remainingNanoseconds = retry.deadlineNanoseconds > now
                ? retry.deadlineNanoseconds - now
                : 0
            return .init(
                result: .unavailable(.busy(
                    retryAfterMilliseconds: Int(exactly: remainingNanoseconds / 1_000_000)
                )),
                ownership: .notAcquired
            )
        }
        if let existing = codemapSessionsByRootEpoch[rootEpoch],
           !codemapAuthorityMatchesLoadedRoot(existing.authority)
        {
            _ = detachCodemapSession(
                rootEpoch: rootEpoch,
                invalidationCommands: [.repositoryAuthority]
            )
            return .init(result: .unavailable(.busy(retryAfterMilliseconds: nil)), ownership: .notAcquired)
        }

        if case let .unavailable(reason)? =
            codemapSessionsByRootEpoch[rootEpoch]?.setupDisposition,
            codemapUnavailableIsStable(reason)
        {
            // `nonGit` is only ever a negative Git preflight result now, so it can no longer be a
            // terminal session disposition and needs no positive-proof escape hatch here.
            return .init(result: .unavailable(reason), ownership: .notAcquired)
        }

        var demandEligibilityEvidence: WorkspaceCodemapRootEligibilityEvidence?
        if codemapSessionsByRootEpoch[rootEpoch] == nil {
            let eligibility = await resolveCodemapEligibility(authority: authority)
            guard codemapPreflightAuthorityIsCurrent(authority),
                  let currentFile = filesByID[file.id],
                  currentFile == file,
                  rootStatesByID[file.rootID]?
                  .fileIDsByRelativePath[file.standardizedRelativePath] == file.id
            else {
                return .init(result: .unavailable(.staleCurrentness), ownership: .notAcquired)
            }
            switch eligibility {
            case let .eligible(evidence):
                demandEligibilityEvidence = evidence
            case let .terminal(reason):
                installCodemapTerminalSetupDisposition(.rootTerminal(reason), authority: authority)
                return .init(result: .unavailable(.rootTerminal(reason)), ownership: .notAcquired)
            case let .transient(reason):
                return .init(result: .unavailable(.rootTransient(reason)), ownership: .notAcquired)
            case .stale:
                return .init(result: .unavailable(.staleCurrentness), ownership: .notAcquired)
            case .cancelled:
                return .init(result: .unavailable(.cancelled), ownership: .notAcquired)
            }
        }

        if var session = codemapSessionsByRootEpoch[rootEpoch],
           var existing = session.demandsByFileID[file.id]
        {
            switch existing.result {
            case .pending, .ready:
                let joinedTicket = retainedCodemapTicket(for: existing.ticket)
                await codemapDemandRequestHook(joinedTicket)
                existing.retainIDs.insert(joinedTicket.retainID)
                session.demandsByFileID[file.id] = existing
                codemapSessionsByRootEpoch[rootEpoch] = session
                return .init(
                    result: codemapDemandResult(existing.result, for: joinedTicket),
                    ownership: .joined(joinedTicket)
                )
            case let .unavailable(reason) where codemapUnavailableIsStable(reason):
                return .init(result: existing.result, ownership: .notAcquired)
            case .unavailable:
                break
            }
        }
        if case let .unavailable(reason)? =
            codemapSessionsByRootEpoch[rootEpoch]?.setupDisposition,
            !codemapUnavailableIsStable(reason)
        {
            if codemapGraphIndexBuildRetriesByRootEpoch[rootEpoch] != nil {
                return .init(
                    result: .unavailable(.busy(retryAfterMilliseconds: nil)),
                    ownership: .notAcquired
                )
            }
            // This demand retires the failed session so the next one can set up afresh, but it does
            // not rebuild the graph. Keep the stopped root's own timer, or a root that is only ever
            // read would lose its way back.
            let stopped = codemapGraphIndexRetryExhaustionByRootEpoch[rootEpoch]
            _ = detachCodemapSession(rootEpoch: rootEpoch)
            if let stopped {
                armCodemapSlowSetupRetry(
                    rootEpoch: rootEpoch,
                    attempt: stopped.attempt,
                    slowRetryAttempt: stopped.slowRetryAttempt,
                    failure: stopped.failure,
                    existingDeadline: stopped.nextRetryUptimeNanoseconds
                )
                publishCodemapRootStatusesIfChanged()
            }
            return .init(result: .unavailable(.busy(retryAfterMilliseconds: nil)), ownership: .notAcquired)
        }

        if codemapSessionsByRootEpoch[rootEpoch] == nil {
            var session = CodemapRootSession(authority: authority)
            session.eligibilityEvidence = demandEligibilityEvidence
            codemapSessionsByRootEpoch[rootEpoch] = session
        }

        let pathGeneration = codemapSessionsByRootEpoch[rootEpoch]?
            .pathGenerationsByRelativePath[file.standardizedRelativePath] ?? authority.ingressGeneration
        let ticket = WorkspaceCodemapArtifactDemandTicket(
            retainID: UUID(),
            requestID: UUID(),
            rootEpoch: rootEpoch,
            fileID: file.id,
            requestGeneration: pathGeneration,
            catalogGeneration: authority.catalogGeneration,
            pathGeneration: pathGeneration,
            ingressGeneration: authority.ingressGeneration
        )
        await codemapDemandRequestHook(ticket)
        let owner = WorkspaceCodemapLiveDemandOwner()
        let completion = CodemapDemandCompletion()
        var record = CodemapDemandRecord(
            ticket: ticket,
            identity: identity,
            language: language,
            owner: owner,
            completion: completion,
            retainIDs: [ticket.retainID],
            result: .pending(ticket),
            task: nil
        )

        _ = ensureCodemapSetupTask(authority: authority, evidence: demandEligibilityEvidence)

        codemapSessionsByRootEpoch[rootEpoch]?.demandsByFileID[file.id] = record
        #if DEBUG
            codemapDemandTaskCreationCountForTesting += 1
        #endif
        // Explicit demand requests preserve the caller's priority; background/prefetch work runs at utility priority.
        let demandTaskPriority: TaskPriority? = priority == .demand ? nil : .utility
        let demandTask = Task(priority: demandTaskPriority) { [weak self, completion] in
            defer { completion.resolve() }
            guard let self else { return }
            await performCodemapDemand(ticket: ticket, priority: priority)
        }
        record.task = demandTask
        codemapSessionsByRootEpoch[rootEpoch]?.demandsByFileID[file.id] = record
        return .init(result: .pending(ticket), ownership: .created(ticket))
    }

    func codemapArtifactDemandStatus(
        _ ticket: WorkspaceCodemapArtifactDemandTicket
    ) -> WorkspaceCodemapArtifactDemandResult {
        guard codemapDemandIsCurrent(ticket),
              let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
              .demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket)
        else {
            return .unavailable(.staleCurrentness)
        }
        guard record.retainIDs.contains(ticket.retainID) else {
            if case .unavailable(.cancelled) = record.result {
                return .unavailable(.cancelled)
            }
            return .unavailable(.staleCurrentness)
        }
        return codemapDemandResult(record.result, for: ticket)
    }

    func waitForCodemapArtifactDemandChange(
        _ ticket: WorkspaceCodemapArtifactDemandTicket,
        deadline: ContinuousClock.Instant
    ) async -> WorkspaceCodemapArtifactDemandResult {
        guard codemapDemandIsCurrent(ticket),
              let record = codemapSessionsByRootEpoch[ticket.rootEpoch]?
              .demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket),
              record.retainIDs.contains(ticket.retainID)
        else {
            return .unavailable(.staleCurrentness)
        }

        let current = codemapDemandResult(record.result, for: ticket)
        guard case .pending = current, record.task != nil else {
            return current
        }
        await record.completion.wait(until: deadline)
        return codemapArtifactDemandStatus(ticket)
    }

    func retryBusyCodemapArtifactDemand(
        _ ticket: WorkspaceCodemapArtifactDemandTicket,
        priority: CodeMapArtifactBuildPriority
    ) async -> WorkspaceCodemapArtifactDemandResult {
        guard codemapDemandIsCurrent(ticket),
              var session = codemapSessionsByRootEpoch[ticket.rootEpoch],
              let record = session.demandsByFileID[ticket.fileID],
              codemapTicketsShareDemand(record.ticket, ticket),
              record.retainIDs.contains(ticket.retainID),
              case .unavailable(.busy) = record.result
        else {
            return codemapArtifactDemandStatus(ticket)
        }
        guard record.retainIDs.count == 1 else {
            return codemapDemandResult(record.result, for: ticket)
        }
        session.demandsByFileID.removeValue(forKey: ticket.fileID)
        let bundle = session.bundlesByRequestID.removeValue(forKey: ticket.requestID)
        codemapSessionsByRootEpoch[ticket.rootEpoch] = session
        bundle?.close()
        if let engine = session.engine {
            await codemapCancellationCleanupHook(ticket)
            _ = await engine.cancel(owner: record.owner)
        }
        guard !Task.isCancelled else { return .unavailable(.cancelled) }
        return await requestCodemapArtifact(forFileID: ticket.fileID, priority: priority)
    }

    package func queryCodemapStructureGraphs(
        seedFileIDs: [UUID],
        direction: WorkspaceCodemapStructureTraversalDirection?,
        maximumDepth: Int,
        budget: WorkspaceCodemapGraphQueryBudget,
        rootScope: WorkspaceLookupRootScope,
        logicalRootDisplayNamesByRootID: [UUID: String] = [:]
    ) async throws -> WorkspaceCodemapStructureAggregateResult {
        try Task.checkCancellation()
        let scopedRoots = rootsForPathLookup(scope: rootScope)
        let allowedRootIDs = Set(scopedRoots.map(\.id))
        let defaultRootLabels = WorkspaceLogicalRootIdentity.labels(for: scopedRoots.compactMap { root in
            guard let state = rootStatesByID[root.id] else { return nil }
            return WorkspaceLogicalRootIdentity.RootDescriptor(
                physicalRootID: root.id,
                rootEpoch: WorkspaceCodemapRootEpoch(
                    rootID: root.id,
                    rootLifetimeID: state.lifetimeID
                ),
                preferredName: root.name
            )
        })
        let rootLabels = defaultRootLabels.merging(logicalRootDisplayNamesByRootID) { _, supplied in supplied }
        var requestIssues: [WorkspaceCodemapStructureIssueRecord] = []
        var seedsByRootEpoch: [WorkspaceCodemapRootEpoch: [UUID]] = [:]
        var seedPathsByFileID: [UUID: String] = [:]
        var seenFileIDs = Set<UUID>()
        for fileID in seedFileIDs where seenFileIDs.insert(fileID).inserted {
            guard let file = filesByID[fileID], isDiscoverableFileID(fileID),
                  allowedRootIDs.contains(file.rootID),
                  let state = rootStatesByID[file.rootID],
                  state.fileIDsByRelativePath[file.standardizedRelativePath] == fileID
            else {
                requestIssues.append(WorkspaceCodemapStructureIssueRecord(
                    code: "path_not_found",
                    phase: "seed_resolution",
                    path: nil,
                    retryable: false,
                    retryAfterMilliseconds: nil,
                    attempted: nil,
                    limit: nil,
                    message: "A requested seed is no longer available in the captured root scope."
                ))
                continue
            }
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: file.rootID,
                rootLifetimeID: state.lifetimeID
            )
            let seedPath = WorkspaceCodemapLogicalPresentationPath(
                rootDisplayName: rootLabels[file.rootID] ?? state.root.name,
                standardizedRelativePath: file.standardizedRelativePath
            )?.displayPath
            let fileExtension = (file.name as NSString).pathExtension
            guard SyntaxManager.supportsCodeMap(fileExtension: fileExtension),
                  SyntaxManager.shared.language(forFileExtension: fileExtension) != nil
            else {
                requestIssues.append(.init(
                    code: "unsupported_file_type", phase: "seed_resolution", path: seedPath,
                    retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil,
                    message: "This file type does not support Code Maps."
                ))
                continue
            }
            seedsByRootEpoch[rootEpoch, default: []].append(fileID)
            seedPathsByFileID[fileID] = seedPath
        }

        var remainingNodes = budget.maximumNodeCount
        var remainingEdges = budget.maximumEdgeCount
        var remainingBytes = budget.maximumGraphByteCount
        var roots: [WorkspaceCodemapStructureRootResult] = []
        for rootEpoch in seedsByRootEpoch.keys.sorted(by: codemapRootEpochPrecedes) {
            try Task.checkCancellation()
            guard let state = rootStatesByID[rootEpoch.rootID],
                  state.lifetimeID == rootEpoch.rootLifetimeID
            else { continue }
            let rootName = rootLabels[rootEpoch.rootID] ?? state.root.name
            let rootSeedIDs = (seedsByRootEpoch[rootEpoch] ?? []).sorted {
                let lhs = seedPathsByFileID[$0] ?? $0.uuidString
                let rhs = seedPathsByFileID[$1] ?? $1.uuidString
                if lhs != rhs { return lhs.utf8.lexicographicallyPrecedes(rhs.utf8) }
                return $0.uuidString < $1.uuidString
            }
            if codemapGenerationIsSuspended(rootEpoch: rootEpoch) {
                roots.append(unavailableCodemapStructureRoot(
                    rootEpoch: rootEpoch, rootName: rootName, seedFileIDs: rootSeedIDs,
                    seedPathsByFileID: seedPathsByFileID,
                    code: codeMapsGloballyDisabled ? "codemaps_disabled" : (
                        codemapSuspendedRootEpochs.contains(rootEpoch) ? "root_paused" : "repository_excluded"
                    ),
                    message: codeMapsGloballyDisabled
                        ? "Codemap generation is disabled globally."
                        : (
                            codemapSuspendedRootEpochs.contains(rootEpoch)
                                ? "Code Map generation is paused for this root. Resume it to index code structure."
                                : "This root is excluded by repository policy."
                        )
                ))
                continue
            }
            let raw: WorkspaceCodemapGraphStructureRootResult
            if remainingNodes <= 0 || remainingBytes == 0 {
                raw = WorkspaceCodemapGraphStructureRootResult(
                    rootEpoch: rootEpoch,
                    status: .partial,
                    coverage: nil,
                    updatesPending: false,
                    reconciling: false,
                    receipt: nil,
                    seeds: rootSeedIDs.map {
                        WorkspaceCodemapGraphStructureSeed(
                            fileID: $0,
                            standardizedRelativePath: filesByID[$0]?.standardizedRelativePath,
                            state: .notIndexed
                        )
                    },
                    nodes: [],
                    edges: [],
                    unresolved: [],
                    truncation: WorkspaceCodemapGraphStructureTruncation(droppedNodeCount: rootSeedIDs.count),
                    issues: [.sizeLimit]
                )
            } else if let session = codemapSessionsByRootEpoch[rootEpoch],
                      codemapAuthorityIsCurrent(session.authority),
                      let engine = session.engine,
                      // A committed graph keeps answering after indexing finishes, so this serving
                      // boundary validates the root binding itself instead of relying on graph
                      // work that may no longer be running.
                      await engine.rootAuthorityIsCurrentForServing(rootEpoch: rootEpoch),
                      codemapAuthorityIsCurrent(session.authority),
                      let graph = await engine.selectionGraph(rootEpoch: rootEpoch)
            {
                let capturedAuthority = session.authority
                raw = try await graph.traverseLatest(WorkspaceCodemapGraphStructureQuery(
                    seedFileIDs: rootSeedIDs,
                    direction: direction,
                    maximumDepth: maximumDepth,
                    budget: WorkspaceCodemapGraphQueryBudget(
                        maximumTokenCount: budget.maximumTokenCount,
                        maximumNodeCount: remainingNodes,
                        maximumEdgeCount: remainingEdges,
                        maximumGraphByteCount: remainingBytes,
                        graphEvidenceTokenCount: budget.graphEvidenceTokenCount,
                        renderTokenCount: budget.renderTokenCount
                    )
                ))
                if let receipt = raw.receipt {
                    let affectedFileIDs = Set(raw.nodes.map(\.fileID)).union(raw.seeds.map(\.fileID))
                    switch await graph.revalidate(receipt, affectedFileIDs: affectedFileIDs) {
                    case .valid:
                        break
                    case .invalid, .revoked:
                        roots.append(unavailableCodemapStructureRoot(
                            rootEpoch: rootEpoch,
                            rootName: rootName,
                            seedFileIDs: rootSeedIDs,
                            seedPathsByFileID: seedPathsByFileID,
                            code: "graph_revalidation_failed",
                            message: "The committed graph changed across a destructive safety boundary."
                        ))
                        continue
                    }
                }
                guard codemapSessionsByRootEpoch[rootEpoch]?.authority == capturedAuthority else {
                    roots.append(partialCodemapStructureRoot(
                        raw,
                        rootName: rootName,
                        seedPathsByFileID: seedPathsByFileID,
                        additionalIssue: WorkspaceCodemapStructureIssueRecord(
                            code: "updates_pending",
                            phase: "graph_revalidation",
                            path: nil,
                            retryable: true,
                            retryAfterMilliseconds: 100,
                            attempted: nil,
                            limit: nil,
                            message: "The root advanced while its committed graph result was being assembled."
                        )
                    ))
                    continue
                }
            } else {
                // Unavailability follows the root's actual terminal setup disposition. An admitted
                // root that is still awaiting its graph stays pending, whatever its source mode is.
                let terminalReason = codemapTerminalSetupUnavailableReason(rootEpoch: rootEpoch)
                let isUnavailable = terminalReason != nil
                let pending = WorkspaceCodemapStructureRootResult(
                    rootEpoch: rootEpoch,
                    rootDisplayName: rootName,
                    status: isUnavailable ? .unavailable : .pending,
                    coverage: nil,
                    updatesPending: !isUnavailable,
                    seeds: rootSeedIDs.map {
                        WorkspaceCodemapStructureSeedResult(
                            fileID: $0,
                            path: seedPathsByFileID[$0] ?? rootName,
                            state: isUnavailable ? .notIndexed : .pending
                        )
                    },
                    nodes: [],
                    edges: [],
                    unresolved: [],
                    truncation: nil,
                    issues: [WorkspaceCodemapStructureIssueRecord(
                        code: isUnavailable ? "git_root_unavailable" : "graph_indexing",
                        phase: "graph_snapshot",
                        path: nil,
                        retryable: !isUnavailable,
                        retryAfterMilliseconds: isUnavailable ? nil : 100,
                        attempted: nil,
                        limit: nil,
                        message: isUnavailable
                            ? "Code structure is unavailable because this root has no usable source authority."
                            : "The root-local committed graph is still being initialized."
                    )],
                    receipt: nil
                )
                roots.append(projectCodemapStructureExecutionStatus(pending))
                continue
            }

            let mapped = projectCodemapStructureExecutionStatus(mapCodemapStructureRoot(
                raw,
                rootName: rootName,
                seedPathsByFileID: seedPathsByFileID
            ))
            roots.append(mapped)
            remainingNodes = max(0, remainingNodes - mapped.nodes.count)
            remainingEdges = max(0, remainingEdges - mapped.edges.count)
            var usedBytes = UInt64(0)
            for node in mapped.nodes {
                let nodeBytes = UInt64(node.path.utf8.count) + 96
                usedBytes = usedBytes.addingReportingOverflow(nodeBytes).overflow
                    ? .max
                    : usedBytes + nodeBytes
            }
            for edge in mapped.edges {
                var edgeBytes = UInt64(edge.fromPath.utf8.count + edge.toPath.utf8.count) + 128
                for symbol in edge.symbols {
                    edgeBytes = edgeBytes.addingReportingOverflow(UInt64(symbol.utf8.count)).overflow
                        ? .max
                        : edgeBytes + UInt64(symbol.utf8.count)
                }
                usedBytes = usedBytes.addingReportingOverflow(edgeBytes).overflow
                    ? .max
                    : usedBytes + edgeBytes
            }
            remainingBytes = usedBytes >= remainingBytes ? 0 : remainingBytes - usedBytes
        }

        let hasUsefulData = roots.contains(where: \.hasUsefulData)
        let status: WorkspaceCodemapStructureStatus = if hasUsefulData {
            requestIssues.isEmpty && roots.allSatisfy { $0.status == .ok } ? .ok : .partial
        } else if roots.contains(where: { $0.status == .pending }) {
            .pending
        } else {
            .unavailable
        }
        return WorkspaceCodemapStructureAggregateResult(
            status: status,
            roots: roots,
            issues: requestIssues
        )
    }

    package func revalidateCodemapStructureGraphs(
        _ result: WorkspaceCodemapStructureAggregateResult
    ) async -> [WorkspaceCodemapRootEpoch: WorkspaceCodemapStructureGraphRevalidationResult] {
        var dispositions: [WorkspaceCodemapRootEpoch: WorkspaceCodemapStructureGraphRevalidationResult] = [:]
        for root in result.roots {
            guard let receipt = root.receipt,
                  let session = codemapSessionsByRootEpoch[root.rootEpoch],
                  codemapAuthorityIsCurrent(session.authority),
                  let engine = session.engine
            else {
                if root.hasUsefulData {
                    dispositions[root.rootEpoch] = .invalid(
                        code: "graph_unavailable",
                        message: "The root-local graph is no longer available."
                    )
                }
                continue
            }
            // Accepting a receipt is a serving boundary of its own. The committed graph still
            // carries the authority it was built under, so an unannounced physical replacement can
            // only be observed by revalidating the root binding here as well; a failed check
            // invalidates the receipt instead of preserving its structure.
            guard await engine.rootAuthorityIsCurrentForServing(rootEpoch: root.rootEpoch),
                  codemapSessionsByRootEpoch[root.rootEpoch]?.authority == session.authority,
                  let graph = await engine.selectionGraph(rootEpoch: root.rootEpoch)
            else {
                dispositions[root.rootEpoch] = .invalid(
                    code: "graph_revalidation_failed",
                    message: "The root binding changed after this structure result was produced."
                )
                continue
            }
            let affectedFileIDs = Set(root.nodes.map(\.fileID)).union(root.seeds.map(\.fileID))
            let graphDisposition = await graph.revalidate(receipt, affectedFileIDs: affectedFileIDs)
            guard codemapSessionsByRootEpoch[root.rootEpoch]?.authority == session.authority else {
                dispositions[root.rootEpoch] = .invalid(
                    code: "graph_revalidation_failed",
                    message: "The root binding changed after this structure result was produced."
                )
                continue
            }
            switch graphDisposition {
            case let .valid(freshness):
                dispositions[root.rootEpoch] = .valid(updatesPending: freshness != .current)
            case .invalid:
                dispositions[root.rootEpoch] = .invalid(
                    code: "graph_revalidation_failed",
                    message: "The committed graph crossed a destructive safety boundary."
                )
            case .revoked:
                dispositions[root.rootEpoch] = .invalid(
                    code: "graph_revoked",
                    message: "The root-local committed graph was revoked."
                )
            }
        }
        return dispositions
    }

    func mapCodemapStructureRoot(
        _ raw: WorkspaceCodemapGraphStructureRootResult,
        rootName: String,
        seedPathsByFileID: [UUID: String]
    ) -> WorkspaceCodemapStructureRootResult {
        func logicalPath(fileID: UUID, relativePath: String?) -> String {
            if let seedPath = seedPathsByFileID[fileID] { return seedPath }
            guard let relativePath,
                  let path = WorkspaceCodemapLogicalPresentationPath(
                      rootDisplayName: rootName,
                      standardizedRelativePath: relativePath
                  )
            else { return rootName }
            return path.displayPath
        }
        let nodePaths = Dictionary(uniqueKeysWithValues: raw.nodes.map {
            ($0.fileID, logicalPath(fileID: $0.fileID, relativePath: $0.standardizedRelativePath))
        })
        return WorkspaceCodemapStructureRootResult(
            rootEpoch: raw.rootEpoch,
            rootDisplayName: rootName,
            status: raw.status,
            coverage: raw.coverage,
            updatesPending: raw.updatesPending,
            seeds: raw.seeds.map {
                WorkspaceCodemapStructureSeedResult(
                    fileID: $0.fileID,
                    path: logicalPath(fileID: $0.fileID, relativePath: $0.standardizedRelativePath),
                    state: $0.state
                )
            },
            nodes: raw.nodes.map {
                WorkspaceCodemapStructureNodeResult(
                    fileID: $0.fileID,
                    path: nodePaths[$0.fileID] ?? rootName,
                    depth: $0.depth,
                    isSeed: $0.isSeed,
                    reachedBy: $0.reachedBy
                )
            },
            edges: raw.edges.compactMap {
                guard let from = nodePaths[$0.sourceFileID], let to = nodePaths[$0.targetFileID] else { return nil }
                return WorkspaceCodemapStructureEdgeResult(
                    fromPath: from,
                    toPath: to,
                    symbols: $0.symbols,
                    ambiguous: $0.ambiguous
                )
            },
            unresolved: raw.unresolved.compactMap {
                guard let from = nodePaths[$0.sourceFileID] else { return nil }
                return WorkspaceCodemapStructureUnresolvedResult(
                    fromPath: from,
                    name: $0.referencedName,
                    reason: $0.reason
                )
            },
            truncation: raw.truncation,
            issues: raw.issues.map {
                codemapStructureIssueRecord(
                    $0,
                    path: { fileID in
                        logicalPath(
                            fileID: fileID,
                            relativePath: raw.seeds.first(where: { $0.fileID == fileID })?.standardizedRelativePath
                        )
                    }
                )
            },
            receipt: raw.receipt
        )
    }

    /// Keep committed partial data, but never tell MCP consumers to poll work that has stopped.
    func projectCodemapStructureExecutionStatus(
        _ mapped: WorkspaceCodemapStructureRootResult
    ) -> WorkspaceCodemapStructureRootResult {
        let snapshot = makeCodemapRootStatusSnapshot(rootEpoch: mapped.rootEpoch)
        let mapped = codemapStructureRoot(mapped, reporting: snapshot)
        guard snapshot.availability == .unavailable else { return mapped }
        let nextRetryMilliseconds = snapshot.graphIndexNextRetryUptimeNanoseconds.map { deadline in
            let now = codemapGraphIndexBuildRetryPolicy.nowNanoseconds()
            return Int(clamping: (deadline - min(deadline, now)) / 1_000_000)
        }
        let reason: WorkspaceCodemapStructureStopReason
        let message: String
        switch snapshot.unavailableReason {
        case .budgetLimited:
            reason = .budgetExhausted
            message = snapshot.graphIndexBudget?.terminalMessage ?? "Code Map indexing reached its resource budget."
        case .workerRecoveryExhausted:
            reason = .workerRecoveryExhausted
            message = "Code Map indexing stopped after repeated worker recovery attempts. Use Code Map Retry to restart; polling cannot restart it."
        case .retryExhausted:
            reason = .retryExhausted
            let explanation = snapshot.graphIndexFailure.map { ": \($0.cause.explanation)" } ?? ""
            let automaticRetry = nextRetryMilliseconds.map {
                " It retries automatically in about \(max(1, ($0 + 30000) / 60000)) min."
            } ?? ""
            message = "Code Map indexing stopped after repeated retries\(explanation).\(automaticRetry) Use Code Map Retry to restart now; polling cannot restart it."
        default:
            return mapped
        }
        let issue = WorkspaceCodemapStructureIssueRecord(
            code: reason.rawValue,
            phase: "graph_index",
            path: nil,
            retryable: false,
            retryAfterMilliseconds: nil,
            attempted: snapshot.graphIndexBudget.map { Int(clamping: $0.attempted) },
            limit: snapshot.graphIndexBudget.map { Int(clamping: $0.limit) },
            message: message
        )
        return WorkspaceCodemapStructureRootResult(
            rootEpoch: mapped.rootEpoch,
            rootDisplayName: mapped.rootDisplayName,
            status: mapped.hasUsefulData ? .partial : .unavailable,
            coverage: mapped.coverage,
            updatesPending: false,
            seeds: mapped.seeds.map { seed in
                WorkspaceCodemapStructureSeedResult(
                    fileID: seed.fileID,
                    path: seed.path,
                    state: seed.state == .pending ? .notIndexed : seed.state
                )
            },
            nodes: mapped.nodes,
            edges: mapped.edges,
            unresolved: mapped.unresolved,
            truncation: mapped.truncation,
            issues: mapped.issues.filter {
                !["graph_indexing", "seed_pending", "updates_pending", "watcher_gap_reconciling"].contains($0.code)
            } + [issue],
            receipt: mapped.receipt,
            executionStop: WorkspaceCodemapStructureExecutionStop(
                reason: reason,
                budget: snapshot.graphIndexBudget,
                failure: snapshot.graphIndexFailure,
                nextRetryMilliseconds: reason == .retryExhausted ? nextRetryMilliseconds : nil
            ),
            exclusions: mapped.exclusions
        )
    }

    /// A graph that is missing files must say so, even when every other file is indexed.
    private func codemapStructureRoot(
        _ mapped: WorkspaceCodemapStructureRootResult,
        reporting snapshot: WorkspaceCodemapRootStatusSnapshot
    ) -> WorkspaceCodemapStructureRootResult {
        let exclusions = snapshot.graphIndexExclusions
        guard !exclusions.isEmpty else { return mapped }
        let recheck = snapshot.availability == .ready && snapshot.graphIndexNextRetryUptimeNanoseconds != nil
            ? " Code Map will recheck them automatically." : ""
        return WorkspaceCodemapStructureRootResult(
            rootEpoch: mapped.rootEpoch,
            rootDisplayName: mapped.rootDisplayName,
            status: mapped.status == .ok ? .partial : mapped.status,
            coverage: mapped.coverage,
            updatesPending: mapped.updatesPending,
            seeds: mapped.seeds,
            nodes: mapped.nodes,
            edges: mapped.edges,
            unresolved: mapped.unresolved,
            truncation: mapped.truncation,
            issues: mapped.issues + [WorkspaceCodemapStructureIssueRecord(
                code: "files_excluded",
                phase: "graph_index",
                path: nil,
                retryable: false,
                retryAfterMilliseconds: nil,
                attempted: exclusions.excludedFileCount,
                limit: nil,
                message: "\(exclusions.summary). Their relationships are missing from this graph.\(recheck)"
            )],
            receipt: mapped.receipt,
            executionStop: mapped.executionStop,
            exclusions: exclusions
        )
    }

    func partialCodemapStructureRoot(
        _ raw: WorkspaceCodemapGraphStructureRootResult,
        rootName: String,
        seedPathsByFileID: [UUID: String],
        additionalIssue: WorkspaceCodemapStructureIssueRecord
    ) -> WorkspaceCodemapStructureRootResult {
        let mapped = mapCodemapStructureRoot(raw, rootName: rootName, seedPathsByFileID: seedPathsByFileID)
        return WorkspaceCodemapStructureRootResult(
            rootEpoch: mapped.rootEpoch,
            rootDisplayName: mapped.rootDisplayName,
            status: mapped.hasUsefulData ? .partial : mapped.status,
            coverage: mapped.coverage,
            updatesPending: true,
            seeds: mapped.seeds,
            nodes: mapped.nodes,
            edges: mapped.edges,
            unresolved: mapped.unresolved,
            truncation: mapped.truncation,
            issues: mapped.issues + [additionalIssue],
            receipt: mapped.receipt
        )
    }

    func unavailableCodemapStructureRoot(
        rootEpoch: WorkspaceCodemapRootEpoch,
        rootName: String,
        seedFileIDs: [UUID],
        seedPathsByFileID: [UUID: String],
        code: String,
        message: String
    ) -> WorkspaceCodemapStructureRootResult {
        WorkspaceCodemapStructureRootResult(
            rootEpoch: rootEpoch,
            rootDisplayName: rootName,
            status: .unavailable,
            coverage: nil,
            updatesPending: false,
            seeds: seedFileIDs.map {
                WorkspaceCodemapStructureSeedResult(
                    fileID: $0,
                    path: seedPathsByFileID[$0] ?? rootName,
                    state: .notIndexed
                )
            },
            nodes: [],
            edges: [],
            unresolved: [],
            truncation: nil,
            issues: [WorkspaceCodemapStructureIssueRecord(
                code: code,
                phase: "graph_revalidation",
                path: nil,
                retryable: false,
                retryAfterMilliseconds: nil,
                attempted: nil,
                limit: nil,
                message: message
            )],
            receipt: nil
        )
    }

    func codemapStructureIssueRecord(
        _ issue: WorkspaceCodemapGraphStructureIssue,
        path: (UUID) -> String
    ) -> WorkspaceCodemapStructureIssueRecord {
        switch issue {
        case .emptySeeds:
            .init(code: "empty_seeds", phase: "seed_resolution", path: nil, retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil, message: "No usable seed files were supplied.")
        case .updatesPending:
            .init(code: "updates_pending", phase: "graph_snapshot", path: nil, retryable: true, retryAfterMilliseconds: 100, attempted: nil, limit: nil, message: "The committed graph is usable but newer updates are pending.")
        case .watcherGapReconciling:
            .init(code: "watcher_gap_reconciling", phase: "graph_snapshot", path: nil, retryable: true, retryAfterMilliseconds: 100, attempted: nil, limit: nil, message: "The root is reconciling a watcher gap; committed graph data remains usable.")
        case .indexing:
            .init(code: "graph_indexing", phase: "graph_snapshot", path: nil, retryable: true, retryAfterMilliseconds: 100, attempted: nil, limit: nil, message: "The root graph is still indexing.")
        case let .seedPending(fileID):
            .init(code: "seed_pending", phase: "graph_snapshot", path: path(fileID), retryable: true, retryAfterMilliseconds: 100, attempted: nil, limit: nil, message: "The seed has not contributed to the committed graph yet.")
        case let .seedNotIndexed(fileID):
            .init(code: "seed_not_indexed", phase: "graph_snapshot", path: path(fileID), retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil, message: "The seed is not indexed in the committed graph.")
        case let .seedExcluded(fileID):
            .init(code: "seed_excluded", phase: "graph_snapshot", path: path(fileID), retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil, message: "The seed is excluded from codemap indexing.")
        case let .seedFenced(fileID):
            .init(code: "seed_fenced", phase: "graph_revalidation", path: path(fileID), retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil, message: "The seed crossed a destructive safety fence.")
        case .sizeLimit:
            .init(code: "graph_size_limit", phase: "graph_traversal", path: nil, retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil, message: "Graph output was deterministically truncated to fit the requested output size.")
        case .deadline:
            .init(code: "graph_deadline", phase: "graph_traversal", path: nil, retryable: true, retryAfterMilliseconds: 100, attempted: nil, limit: nil, message: "The fixed graph traversal deadline was reached; partial data remains usable.")
        case .graphRevoked:
            .init(code: "graph_revoked", phase: "graph_snapshot", path: nil, retryable: false, retryAfterMilliseconds: nil, attempted: nil, limit: nil, message: "The root-local committed graph is unavailable.")
        case .graphPending:
            .init(code: "graph_indexing", phase: "graph_snapshot", path: nil, retryable: true, retryAfterMilliseconds: 100, attempted: nil, limit: nil, message: "No committed graph snapshot is available yet.")
        }
    }

    func codemapRootEpochPrecedes(
        _ lhs: WorkspaceCodemapRootEpoch,
        _ rhs: WorkspaceCodemapRootEpoch
    ) -> Bool {
        if lhs.rootID != rhs.rootID {
            return lhs.rootID.uuidString < rhs.rootID.uuidString
        }
        return lhs.rootLifetimeID.uuidString < rhs.rootLifetimeID.uuidString
    }

    func freezeCodemapPresentation(
        _ requests: [WorkspaceCodemapPresentationRequest]
    ) -> WorkspaceCodemapPresentationFreezeDisposition {
        #if DEBUG
            codemapPresentationFreezeRequestCountForTesting += 1
        #endif
        guard !requests.isEmpty else {
            return .unavailable(.emptyRequest)
        }
        let entryLimit = Self.maximumCodemapPresentationRequestsPerBundle
        guard requests.count <= entryLimit else {
            return .unavailable(.entryLimitExceeded(limit: entryLimit))
        }

        let rootEpoch = requests[0].ticket.rootEpoch
        guard requests.allSatisfy({ $0.ticket.rootEpoch == rootEpoch }) else {
            return .unavailable(.mixedRootEpoch)
        }

        var fileIDs = Set<UUID>()
        for request in requests where !fileIDs.insert(request.ticket.fileID).inserted {
            return .unavailable(.duplicateFileID(request.ticket.fileID))
        }

        guard let originalSession = codemapSessionsByRootEpoch[rootEpoch] else {
            return .unavailable(.staleCurrentness)
        }
        let retainedLimit = Self.maximumRetainedCodemapPresentationRecordsPerRoot
        guard originalSession.presentationRecordsByID.count < retainedLimit else {
            return .unavailable(.retainedBundleLimitExceeded(limit: retainedLimit))
        }

        var pairs: [(
            entry: WorkspaceCodemapFrozenPresentationEntry,
            handle: WorkspaceCodemapLiveFrozenArtifactHandle
        )] = []
        pairs.reserveCapacity(requests.count)

        for request in requests {
            let ticket = request.ticket
            guard codemapDemandIsCurrent(ticket),
                  let demandRecord = codemapSessionsByRootEpoch[rootEpoch]?
                  .demandsByFileID[ticket.fileID],
                  codemapTicketsShareDemand(demandRecord.ticket, ticket)
            else {
                return .unavailable(.staleCurrentness)
            }

            let ready: WorkspaceCodemapArtifactDemandReady
            switch demandRecord.result {
            case let .pending(pendingTicket):
                guard pendingTicket == ticket else {
                    return .unavailable(.staleCurrentness)
                }
                return .unavailable(.pending(ticket))
            case let .unavailable(reason):
                return .unavailable(.demandUnavailable(ticket, reason))
            case let .ready(currentReady):
                ready = currentReady
            }

            guard codemapTicketsShareDemand(ready.ticket, ticket),
                  ready.identity == demandRecord.identity,
                  ready.identity.rootID == ticket.rootEpoch.rootID,
                  ready.identity.rootLifetimeID == ticket.rootEpoch.rootLifetimeID,
                  ready.identity.fileID == ticket.fileID,
                  ready.snapshot.rootEpoch == ticket.rootEpoch,
                  ready.snapshot.fileID == ticket.fileID,
                  ready.snapshot.requestGeneration == ticket.requestGeneration
            else {
                return .unavailable(.staleCurrentness)
            }
            guard request.logicalPath.standardizedRelativePath ==
                ready.identity.standardizedRelativePath,
                request.logicalPath.standardizedRelativePath ==
                ready.snapshot.standardizedRelativePath
            else {
                return .unavailable(.logicalPathMismatch(ticket.fileID))
            }

            let artifactKey: CodeMapArtifactKey
            let outcome: WorkspaceCodemapLiveArtifactOutcome
            do {
                artifactKey = try ready.handle.artifactKey()
                outcome = try ready.handle.outcome()
            } catch {
                return .unavailable(.handleRevoked(ticket.fileID))
            }
            guard artifactKey == ready.snapshot.artifactKey,
                  outcome == ready.snapshot.outcome
            else {
                return .unavailable(.staleCurrentness)
            }

            pairs.append((
                entry: WorkspaceCodemapFrozenPresentationEntry(
                    ticket: ticket,
                    logicalPath: request.logicalPath,
                    artifactKey: artifactKey,
                    outcome: outcome
                ),
                handle: ready.handle
            ))
        }

        pairs.sort { lhs, rhs in
            let lhsPath = lhs.entry.logicalPath.displayPath
            let rhsPath = rhs.entry.logicalPath.displayPath
            if lhsPath != rhsPath {
                return lhsPath < rhsPath
            }
            return lhs.entry.ticket.fileID.uuidString < rhs.entry.ticket.fileID.uuidString
        }

        for pair in pairs {
            let entry = pair.entry
            guard codemapDemandIsCurrent(entry.ticket),
                  let demandRecord = codemapSessionsByRootEpoch[rootEpoch]?
                  .demandsByFileID[entry.ticket.fileID],
                  case let .ready(ready) = demandRecord.result,
                  codemapPresentationReadyMatches(
                      ready,
                      demandRecord: demandRecord,
                      entry: entry
                  )
            else {
                return .unavailable(.staleCurrentness)
            }
            do {
                guard try pair.handle.artifactKey() == entry.artifactKey,
                      try pair.handle.outcome() == entry.outcome
                else {
                    return .unavailable(.staleCurrentness)
                }
            } catch {
                return .unavailable(.handleRevoked(entry.ticket.fileID))
            }
        }

        guard var currentSession = codemapSessionsByRootEpoch[rootEpoch],
              currentSession.authority == originalSession.authority,
              currentSession.presentationRecordsByID.count < retainedLimit
        else {
            return .unavailable(.staleCurrentness)
        }

        let id = WorkspaceCodemapFrozenPresentationBundleID()
        let entries = pairs.map(\.entry)
        let handles = pairs.map(\.handle)
        var callerHandles: [WorkspaceCodemapLiveFrozenArtifactHandle] = []
        callerHandles.reserveCapacity(handles.count)
        for (index, handle) in handles.enumerated() {
            do {
                try callerHandles.append(handle.retainingLease())
            } catch {
                return .unavailable(.handleRevoked(entries[index].ticket.fileID))
            }
        }
        let record = CodemapPresentationRecord(
            id: id,
            rootEpoch: rootEpoch,
            entries: entries,
            handles: handles,
            requestIDs: Set(entries.map(\.ticket.requestID))
        )
        let bundle = WorkspaceCodemapFrozenPresentationBundle(
            id: id,
            rootEpoch: rootEpoch,
            entries: entries,
            handles: callerHandles
        )
        currentSession.presentationRecordsByID[id] = record
        codemapSessionsByRootEpoch[rootEpoch] = currentSession
        return .ready(bundle)
    }
}
