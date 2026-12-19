import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

extension AgentSessionLinkExecutionRuntime {
    /// Endpoint-addressed scheduling hint, driven by every authoritative queue publication.
    ///
    /// There is no timer and no event bus: a dropped publication is recovered by the next complete
    /// projection refresh, which is the same invariant that lets the reducer skip polling.
    func agentSessionLinkNoteAutoWakeOpportunity(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint) else { return }

        agentSelfCompactSettleStaleParkedNote(session)

        // The explicit snooze cleanup boundary, ahead of every read of the map: due records are
        // removed, references this snapshot no longer carries are pruned, and the one nearest-deadline
        // task is re-armed. This publication *is* the reevaluation the cleanup owes, so nothing here
        // re-enters the pipeline — a recursive submission would be a second evaluation of one edge.
        agentSessionLinkReconcileAutoWakeSnoozes(
            endpoint: endpoint,
            session: session,
            currentReferences: Set(snapshot.autoWakeLanes.map(\.reference))
        )

        // A held conversation cannot reserve even a parked attempt. Retraction uses the
        // existing tombstone rules; the canonical queue remains owned by the reducer.
        if session.claudeContextBlocksAutoWake {
            cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            return
        }

        if let attempt = session.oversight.pendingAutoWake,
           attempt.isPeriodic,
           attempt.observerEndpoint == endpoint
        {
            session.oversight.autoWakeReevaluationOwed = true
            agentSessionLinkFenceAutoWakeSelectionChange(for: endpoint)
            return
        }

        // Content gone: a natural turn claimed it, or membership moved. Release the reservation
        // without a transcript row — nothing was ever delivered under this wake's name.
        guard snapshot.isDeliverable, snapshot.hasDeliverableContent else {
            // Once content is acknowledged or removed, an old failure must not suppress a later
            // independent edge with the same shape. A dispatching attempt retains its identity until
            // its own physical outcome settles; `cancel` deliberately refuses this queue-side race.
            session.oversight.clearWakeSuppression()
            if session.oversight.pendingAutoWake?.phase != .cancelledBeforeDispatch {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .naturalDeliveryWon)
            }
            return
        }

        let fingerprint = snapshot.wakeEligibilityFingerprint
        // Manual permission belongs only to the attempt's original endpoint and queue epoch.
        let reservationBasis = session.oversight.pendingAutoWake.flatMap { attempt in
            attempt.observerEndpoint == endpoint && attempt.queueEpoch == snapshot.queueEpoch
                ? attempt.admissionBasis : nil
        }
        let admission = agentSessionLinkAutoWakeAdmission(
            snapshot,
            session: session,
            endpoint: endpoint,
            basis: reservationBasis
        )
        let requiredOverseerMessageOccurrence = admission.requiredOverseerMessageOccurrence(
            fingerprint: fingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint
        )
        let requiredAttentionOccurrence = admission.requiredAttentionOccurrence(
            fingerprint: fingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint
        )
        let hasUnsuppressedAdmissionBasis = admission.hasUnsuppressedAdmissionBasis(
            fingerprint: fingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint
        )

        // A tombstoned attempt is deliberately *not* retired here, however dead it looks.
        //
        // It is the fence. Providers do not mint the wake's dispatch ID — they use their own, and
        // `agentSessionLinkEffectiveDispatchID` rewrites it to the wake's only while an attempt exists
        // in `.preparingDispatch`, `.cancelledBeforeDispatch`, or `.dispatching`. Clearing the
        // tombstone while a provider path is still preparing would make that rewrite stop firing, so
        // `agentSessionLinkAcquirePhysicalDispatch` would take its ordinary-dispatch early return and
        // wave the call through unfenced — delivering lane content with no claim, admission basis, or
        // provenance row. The reevaluation this publication owes is replayed once the tombstone's
        // own finalizer settles instead; see `agentSessionLinkAwaitPhysicalDispatchSettlement`.

        // One attempt absorbs newer revisions. A metadata-only revision deliberately does not clear a
        // failed attempt's suppression, so improving payload fidelity cannot re-trigger a provider
        // that already refused.
        if var attempt = session.oversight.pendingAutoWake {
            if attempt.observerEndpoint != endpoint || attempt.queueEpoch != snapshot.queueEpoch {
                if agentSessionLinkAutoWakeAttemptCanScheduleReevaluation(attempt) {
                    // A scheduled/parked attempt owns no provider boundary. Retire it and let this
                    // same publication continue through the empty-slot path below, so a one-shot
                    // attention in the replacement epoch does not need a second publication.
                    cancelAgentSessionLinkAutoWake(
                        for: attempt.observerEndpoint,
                        reason: .endpointInvalidated
                    )
                } else {
                    // Preparation/transport still owns the old identity. Keep (or install) its
                    // fence, and remember that the replacement publication must be evaluated once a
                    // provable release occurs.
                    session.oversight.autoWakeReevaluationOwed = true
                    if attempt.phase != .cancelledBeforeDispatch {
                        cancelAgentSessionLinkAutoWake(
                            for: attempt.observerEndpoint,
                            reason: .endpointInvalidated
                        )
                    }
                    return
                }
            } else {
                let revision = max(attempt.queueRevision, snapshot.queueRevision)
                attempt.queue?.revision = revision
                attempt.queue?.fingerprint = fingerprint
                if agentSessionLinkAutoWakeAttemptCanScheduleReevaluation(attempt), !attempt.isManual {
                    // Do not let a required attention or overseer-message basis disappear into the
                    // mutable status attempt race unless a genuinely unsuppressed ordinary basis
                    // replaced it.
                    let hadRequiredPurposeful = attempt.requiredAttentionOccurrence != nil
                        || attempt.requiredOverseerMessageOccurrence != nil
                    if requiredOverseerMessageOccurrence != nil
                        || requiredAttentionOccurrence != nil
                        || !hadRequiredPurposeful
                        || hasUnsuppressedAdmissionBasis
                    {
                        attempt.admissionBasis = requiredOverseerMessageOccurrence
                            .map(AgentSessionLinkWakeAdmissionDecision.Basis.purposefulOverseerMessage)
                            ?? requiredAttentionOccurrence
                            .map(AgentSessionLinkWakeAdmissionDecision.Basis.purposefulAttention)
                            ?? .routineStatusOrOverflow
                    }
                }
                session.oversight.pendingAutoWake = attempt
                // Unlike automatic admission, a manual one-shot cancels rather than parking if
                // readiness is lost. Preserve publications it absorbs for ordinary reevaluation.
                if attempt.isManual || !agentSessionLinkAutoWakeAttemptCanScheduleReevaluation(attempt) {
                    session.oversight.autoWakeReevaluationOwed = true
                }
                // Immediate reevaluation rather than leaving it to the run loop: a snooze installed while
                // this attempt was scheduled must retract it here if it was the attempt's only basis, and
                // must leave it alone when another unsnoozed lane still admits. `cancel` owns the phase
                // rules — `.preparingDispatch` becomes `.cancelledBeforeDispatch`, `.dispatching` is never
                // touched.
                guard admission.hasAdmissionBasis else {
                    // A tombstone is *already* cancelled, and cancelling it again is not idempotent:
                    // `cancel` only converts `.preparingDispatch` into a tombstone, so a second call
                    // falls through and clears the slot outright — which deletes the dispatch-ID rewrite
                    // that keeps a still-preparing provider path fenced. Losing the basis twice is the
                    // ordinary case here, not an exotic one: the snoozed lane publishing again, an
                    // extension, or even a repeated `already_snoozed` re-drives this path while the
                    // tombstone stands. Leave the release to the finalizer that can prove no transport
                    // call happened.
                    if attempt.phase != .cancelledBeforeDispatch {
                        cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
                    }
                    agentSessionLinkLogAutoWakeGate(
                        endpoint,
                        fingerprint,
                        "absorbed.basisLost"
                    )
                    return
                }
                agentSessionLinkScheduleAutoWakeReevaluation(wakeID: attempt.wakeID, endpoint: endpoint)
                agentSessionLinkLogAutoWakeGate(endpoint, fingerprint, "absorbed")
                return
            }
        }

        let admittedBasis: AgentSessionLinkWakeAdmissionDecision.Basis
        switch agentSessionLinkWakeAdmissionDecision(admission, fingerprint: fingerprint, session: session) {
        case let .suppress(reason):
            agentSessionLinkLogAutoWakeGate(endpoint, fingerprint, reason.rawValue)
            return
        case let .admit(basis):
            admittedBasis = basis
        }

        // Wait outside the reservation slot: a draft may outlive this turn indefinitely.
        // Clear rechecks the current queue, never a batch captured before the edit.
        session.onLinkedWakeComposerChange = { [weak self] session in
            self?.linkedWakeComposerChanged(session, endpoint: endpoint)
        }
        if session.hasLinkedWakeDraft || session.isComposerSubmissionInFlight {
            session.oversight.autoWakeReevaluationOwed = true
            return
        }
        agentSessionLinkReserveAutoWakeAttempt(
            basis: admittedBasis,
            snapshot: snapshot,
            endpoint: endpoint,
            session: session
        )
    }

    private func linkedWakeComposerChanged(_ session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity) {
        guard sessions[endpoint.tabID] === session else { return }
        if let attempt = session.oversight.pendingAutoWake {
            guard attempt.observerEndpoint == endpoint, !attempt.isManual, !attempt.isPeriodic,
                  attempt.phase != .dispatching, attempt.phase != .cancelledBeforeDispatch,
                  session.hasLinkedWakeDraft || (attempt.phase == .preparingDispatch && session.isComposerSubmissionInFlight) else { return }
            // Before preparation, route readiness waits for composer submissions. A submission
            // claim alone may belong to this wake's own Claude compaction.
            session.oversight.autoWakeReevaluationOwed = true
            // Preparation still owns its dispatch identity and its no-call finalizer.
            if agentSessionLinkAutoWakeAttemptCanScheduleReevaluation(attempt) {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            }
        } else if !session.hasLinkedWakeDraft, !session.isComposerSubmissionInFlight,
                  session.oversight.autoWakeReevaluationOwed, agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
        {
            agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
        }
    }

    /// Called only by the exact preparing producer. Never turn an acquired write into a no-call.
    func linkedWakeStartIsCurrent(_ session: TabSession, wakeID: UUID) -> Bool {
        guard let attempt = session.oversight.pendingAutoWake, attempt.wakeID == wakeID,
              !attempt.isPeriodic, attempt.phase == .preparingDispatch else { return false }
        return attempt.isManual || (!session.hasLinkedWakeDraft && !session.isComposerSubmissionInFlight)
    }

    /// Reserves this incarnation's one attempt and schedules its first evaluation.
    ///
    /// The single construction site for a wake identity, shared by ordinary admission and `Wake now`.
    /// Not a second dispatch path: everything after scheduling is the existing pipeline, evaluated
    /// under the basis recorded here.
    func agentSessionLinkReserveAutoWakeAttempt(
        basis: AgentSessionLinkWakeAdmissionDecision.Basis,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession
    ) {
        let attempt = AgentSessionLinkAutoWakeAttempt(
            wakeID: UUID(),
            observerEndpoint: endpoint,
            queueEpoch: snapshot.queueEpoch,
            queueRevision: snapshot.queueRevision,
            wakeFingerprint: snapshot.wakeEligibilityFingerprint,
            admissionBasis: basis,
            attemptedFingerprint: nil,
            physicalOutcome: .notAttempted,
            phase: .scheduled,
            task: nil
        )
        session.oversight.pendingAutoWake = attempt
        agentSessionLinkScheduleAutoWakeReevaluation(wakeID: attempt.wakeID, endpoint: endpoint)
        agentSessionLinkLogAutoWakeGate(
            endpoint,
            snapshot.wakeEligibilityFingerprint,
            basis == .manual ? "scheduled.manual" : "scheduled"
        )
    }

    /// Releases an unaccepted attempt. Never retracts a provider call that may already be in flight.
    func cancelAgentSessionLinkAutoWake(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        reason: AgentSessionLinkAutoWakeCancellationReason
    ) {
        guard let session = sessions[endpoint.tabID],
              let attempt = session.oversight.pendingAutoWake,
              attempt.observerEndpoint == endpoint
        else {
            return
        }
        // Past the ownership boundary the physical call may already have happened, so an "ambiguous
        // cancellation" would be a lie in both directions. Let it settle instead — unless this is one
        // of the coordinator's own pre-dispatch decisions, which provably retracts nothing.
        guard attempt.phase != .dispatching || reason.definitivelyNoPhysicalCall else { return }
        if attempt.phase == .cancelledBeforeDispatch, !reason.definitivelyNoPhysicalCall { return }
        if attempt.phase == .preparingDispatch, !reason.definitivelyNoPhysicalCall {
            // Preparation owns the only finalizer that can prove the transport was never called.
            // Mark cancellation intent, but do not cancel that finalizer out from under the attempt.
            var cancelledAttempt = attempt
            cancelledAttempt.phase = .cancelledBeforeDispatch
            session.oversight.pendingAutoWake = cancelledAttempt
            agentSessionLinkLogAutoWakeGate(
                endpoint,
                attempt.wakeFingerprint,
                "cancelled.preDispatch.\(reason.rawValue)"
            )
            return
        }
        attempt.task?.cancel()
        session.oversight.pendingAutoWake = nil
        // The dashboard renders "a wake is already pending" from this slot, so its disappearance has
        // to reach the pill in the same step the slot is cleared.
        requestUIRefresh(tabID: endpoint.tabID)
        agentSessionLinkLogAutoWakeGate(endpoint, attempt.wakeFingerprint, "cancelled.\(reason.rawValue)")
        // Periodic and manual reservations can absorb attention before preparation starts.
        // Once definitively released, they must return that opportunity to automatic admission.
        if attempt.isPeriodic || attempt.isManual {
            agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
        }
    }

    /// Retracts this session's current wake without acknowledging its reducer content.
    /// The exact pending fingerprint stays suppressed until a genuinely new eligible change.
    func agentSessionLinkRetractAutoWakeForUserStop(_ session: TabSession) {
        session.oversight.invalidatePeriodicIdleSpan()
        // A late Stop still retires its original object's periodic span, but must not resolve
        // a replacement's endpoint and cancel namespace-addressed wake work on that object.
        guard sessions[session.tabID] === session,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID) else { return }
        guard let attempt = session.oversight.pendingAutoWake else {
            // A draft-deferred update has no producer ID. Suppress only a currently admissible
            // shape, with a fresh identity that a late acceptance cannot clear.
            guard session.oversight.autoWakeReevaluationOwed, session.hasLinkedWakeDraft || session.isComposerSubmissionInFlight,
                  let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint), snapshot.isDeliverable, snapshot.hasDeliverableContent,
                  case .admit = agentSessionLinkWakeAdmissionDecision(
                      agentSessionLinkAutoWakeAdmission(snapshot, session: session, endpoint: endpoint),
                      fingerprint: snapshot.wakeEligibilityFingerprint, session: session
                  ) else { return }
            session.oversight.suppressWake(snapshot.wakeEligibilityFingerprint, producerWakeID: UUID())
            return
        }
        guard attempt.observerEndpoint == endpoint else { return }
        if let fingerprint = attempt.wakeFingerprint {
            agentSessionLinkSuppressWake(fingerprint, attempt: attempt, session: session)
        }
        cancelAgentSessionLinkAutoWake(for: endpoint, reason: .userStop)
    }

    /// Clears suppression so an explicit off/on cycle can retry a known failure.
    ///
    /// Suppression is the only thing it clears. Admission still has to come from somewhere — a
    /// selected, unsnoozed routine basis or exact purposeful-attention occurrence — so this can retry
    /// a known failure but cannot manufacture a wake out of a queue that has nothing new in it.
    func agentSessionLinkClearAutoWakeSuppression(for endpoint: DomainAgentSessionLinkEndpointIdentity) {
        sessions[endpoint.tabID]?.oversight.clearWakeSuppression()
    }

    // MARK: Dispatch

    func agentSessionLinkScheduleAutoWakeReevaluation(
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
              var attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID,
              attempt.phase == .scheduled || attempt.phase == .awaitingSettlement,
              attempt.task == nil
        else {
            return
        }
        attempt.task = Task { @MainActor [weak self] in
            await self?.agentSessionLinkRunAutoWake(wakeID: wakeID, endpoint: endpoint)
        }
        session.oversight.pendingAutoWake = attempt
    }

    private func agentSessionLinkAutoWakeAttemptCanScheduleReevaluation(
        _ attempt: AgentSessionLinkAutoWakeAttempt
    ) -> Bool {
        attempt.phase == .scheduled || attempt.phase == .awaitingSettlement
    }

    private func agentSessionLinkRunAutoWake(
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async {
        while !Task.isCancelled {
            guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
                  let attempt = session.oversight.pendingAutoWake,
                  attempt.wakeID == wakeID
            else {
                return
            }
            guard agentSessionLinkAutoWakeAttemptIsStillEligible(attempt, session: session) else {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
                return
            }

            agentSelfCompactSettleStaleParkedNote(session)
            if attempt.isPeriodic {
                switch await agentSessionLinkPrepareClaudeWake(attempt, session: session) {
                case .unchanged: await agentSessionLinkRunPeriodicAttempt(attempt, session: session)
                case .recheckAfterCompaction: continue
                case .withholdWake: cancelWakeAfterClaudeMaintenance(wakeID: wakeID, endpoint: endpoint, session: session)
                }
                return
            }
            guard let route = agentSessionLinkAutoWakeRoute(session, refusalPhase: attempt.phase) else {
                // A manual reservation is a one-shot answer to "can this run right now?", which the
                // entry point already answered. If the observer stopped being dispatchable before
                // preparation, release it rather than parking it: the user would otherwise get a
                // silent wake at an unpredictable later moment they never asked for.
                guard agentSessionLinkAutoWakeMayStillSettle(session), !attempt.isManual else {
                    cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
                    return
                }
                agentSessionLinkSetAutoWakePhase(.awaitingSettlement, wakeID: wakeID, endpoint: endpoint)
                // One owned task subscribes to the next readiness event and is cancelled with the
                // attempt. There is no yield loop, timer, or second queue authority.
                for await _ in session.monitorReadinessChangePublisher.values {
                    break
                }
                continue
            }

            let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wakeID)
            if route == .waitingContinuation, session.selectedAgent == .codexExec {
                let expectedWaitID = session.instructionWaitID
                let expectedControllerID = session.codexController.map(ObjectIdentifier.init)
                let readiness = await qualifyProviderInputRoute(for: session)
                guard readiness.allowsDispatch,
                      agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: readiness),
                      let current = agentSessionLinkAutoWakeSession(for: endpoint),
                      current === session,
                      current.oversight.pendingAutoWake?.wakeID == wakeID,
                      current.instructionWaitID == expectedWaitID,
                      current.codexController.map(ObjectIdentifier.init) == expectedControllerID,
                      agentSessionLinkAutoWakeRoute(current) == .waitingContinuation
                else {
                    agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
                    return
                }
            }
            guard agentSessionLinkSelectAutoWakeAdmissionBasis(
                wakeID: wakeID,
                endpoint: endpoint
            ) else {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
                return
            }
            if route == .idleFollowUp, let current = session.oversight.pendingAutoWake {
                switch await agentSessionLinkPrepareClaudeWake(current, session: session) {
                case .unchanged: break
                case .recheckAfterCompaction: continue
                case .withholdWake:
                    cancelWakeAfterClaudeMaintenance(wakeID: wakeID, endpoint: endpoint, session: session)
                    return
                }
            }
            guard session.oversight.pendingAutoWake?.wakeID == wakeID else { return }
            // Reserve the exact rendered lane batch before provider preparation. Budget omission,
            // receipt competition, revocation, and membership drift therefore remain definite
            // no-call outcomes.
            let monitoring = agentSessionLinkDecoratedProviderText(
                "",
                session: session,
                dispatchID: dispatchID
            )
            guard !monitoring.mustAbortDispatch, let reservedClaim = monitoring.claim else {
                agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
                return
            }
            guard agentSessionLinkReservedClaimContainsRequiredAttention(
                reservedClaim,
                wakeID: wakeID,
                session: session
            ) else {
                abandonAgentSessionLinkPromptClaim(reservedClaim)
                agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: dispatchID
                )
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
                return
            }

            guard let startOptions = agentSessionLinkPrepareAutoWakeDispatch(wakeID: wakeID, endpoint: endpoint) else {
                abandonAgentSessionLinkPromptClaim(reservedClaim)
                return
            }
            switch route {
            case .idleFollowUp:
                guard let command = admit(endpoint: endpoint), command.writer.session === session else {
                    abandonAgentSessionLinkPromptClaim(reservedClaim)
                    cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
                    return
                }
                let switchPreparation: ProviderSwitchSendPreparation?
                switch await providerSwitchSendAdmission(
                    session: session, input: "", skipsAugmentation: true,
                    supplementalInput: reservedClaim.fragment, autoWakeID: wakeID,
                    isCurrent: { command.isCurrent && self.agentSessionLinkAutoWakeSession(for: endpoint) === session
                        && self.linkedWakeStartIsCurrent(session, wakeID: wakeID)
                        && self.agentSessionLinkAutoWakeRoute(session) == .idleFollowUp
                    }
                ) {
                case let .success(preparation): switchPreparation = preparation
                case .failure:
                    abandonAgentSessionLinkPromptClaim(reservedClaim)
                    agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
                    return
                }
                #if DEBUG
                    if test_beforeRoutineIdleFollowUpStart?(session, wakeID) == false {
                        abandonAgentSessionLinkPromptClaim(reservedClaim)
                        agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
                        return
                    }
                #endif
                guard linkedWakeStartIsCurrent(session, wakeID: wakeID) else {
                    abandonAgentSessionLinkPromptClaim(reservedClaim)
                    agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
                    return
                }
                let startOutcome = await startAgentRun(
                    command: command,
                    initialMessage: "",
                    directStartOptions: startOptions,
                    providerSwitchPreparation: switchPreparation
                )
                if case .some(.queuedFallback) = startOutcome {
                    // Codex owns a durable queued submission. Keep the wake identity attached until
                    // that queue reaches its physical boundary and reports acceptance or ambiguity.
                    if var queuedAttempt = session.oversight.pendingAutoWake,
                       queuedAttempt.wakeID == wakeID
                    {
                        queuedAttempt.task = nil
                        session.oversight.pendingAutoWake = queuedAttempt
                    }
                    return
                }
            case .waitingContinuation:
                await agentSessionLinkResumeWaitingContinuationForAutoWake(
                    claim: reservedClaim,
                    wakeID: wakeID,
                    endpoint: endpoint
                )
            }

            await agentSessionLinkAwaitPhysicalDispatchSettlement(
                wakeID: wakeID,
                endpoint: endpoint
            )
            return
        }
    }

    private func agentSessionLinkSetAutoWakePhase(
        _ phase: AgentSessionLinkAutoWakeAttempt.Phase,
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard let session = sessions[endpoint.tabID],
              var attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID
        else {
            return
        }
        guard attempt.phase != phase else { return }
        attempt.phase = phase
        session.oversight.pendingAutoWake = attempt
    }

    private func cancelWakeAfterClaudeMaintenance(
        wakeID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity, session: TabSession
    ) {
        guard agentSessionLinkAutoWakeSession(for: endpoint) === session,
              session.oversight.pendingAutoWake?.wakeID == wakeID else { return }
        cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
        if session.oversight.periodicIdleWakeEnabled {
            agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }
    }

    /// Freezes the basis this dispatch is about to be attempted under.
    ///
    /// Called immediately before claim reservation, after every readiness suspension. Status and
    /// overflow preserve their existing precedence: attention is required only when neither already
    /// admits the turn. The occurrence is exact and immutable; later publications may update the
    /// attempt's high-water fingerprint but never replace this prepared basis. A manual reservation
    /// keeps its basis and is only re-checked for content that still admits under manual policy.
    private func agentSessionLinkSelectAutoWakeAdmissionBasis(
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
              var attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID,
              attempt.phase == .scheduled || attempt.phase == .awaitingSettlement,
              let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint),
              snapshot.queueEpoch == attempt.queueEpoch
        else {
            return false
        }
        let admission = agentSessionLinkAutoWakeAdmission(
            snapshot,
            session: session,
            endpoint: endpoint,
            basis: attempt.admissionBasis
        )
        let fingerprint = snapshot.wakeEligibilityFingerprint
        guard admission.hasAdmissionBasis else {
            return false
        }
        if attempt.isManual {
            agentSessionLinkLogAutoWakeGate(endpoint, attempt.wakeFingerprint, "basis.manual")
            return true
        }
        let requiredOverseerMessageOccurrence = admission.requiredOverseerMessageOccurrence(
            fingerprint: fingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint
        )
        let requiredAttentionOccurrence = admission.requiredAttentionOccurrence(
            fingerprint: fingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint
        )
        let hadRequiredPurposeful = attempt.requiredAttentionOccurrence != nil
            || attempt.requiredOverseerMessageOccurrence != nil
        if hadRequiredPurposeful,
           requiredOverseerMessageOccurrence == nil,
           requiredAttentionOccurrence == nil,
           !admission.hasUnsuppressedAdmissionBasis(
               fingerprint: fingerprint,
               suppressed: session.oversight.suppressedWakeFingerprint
           )
        {
            // This attempt was admitted only by purposeful attention or an overseer message, but
            // that exact structural escape is gone. Do not silently downgrade it to the mutable
            // suppressed-status race.
            return false
        }
        attempt.admissionBasis = requiredOverseerMessageOccurrence
            .map(AgentSessionLinkWakeAdmissionDecision.Basis.purposefulOverseerMessage)
            ?? requiredAttentionOccurrence
            .map(AgentSessionLinkWakeAdmissionDecision.Basis.purposefulAttention)
            ?? .routineStatusOrOverflow
        session.oversight.pendingAutoWake = attempt
        let basisLabel = if requiredOverseerMessageOccurrence != nil {
            "basis.overseerMessage"
        } else if requiredAttentionOccurrence != nil {
            "basis.attention"
        } else {
            "basis.statusOrOverflow"
        }
        agentSessionLinkLogAutoWakeGate(
            endpoint,
            attempt.wakeFingerprint,
            basisLabel
        )
        return true
    }

    /// The wake may cross into provider preparation only if the exact purposeful occurrence
    /// (attention or overseer message) whose snooze was bypassed is present in the immutable
    /// rendered claim.
    private func agentSessionLinkReservedClaimContainsRequiredAttention(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        wakeID: UUID,
        session: TabSession
    ) -> Bool {
        guard let attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID
        else {
            return false
        }
        if let requiredMessage = attempt.requiredOverseerMessageOccurrence {
            guard !session.isExcludedFromOverseerMessages,
                  claim.dispatchID == .autoWake(wakeID: wakeID),
                  let passive = claim.passive,
                  passive.observerEndpoint == attempt.observerEndpoint,
                  passive.receipt.queueEpoch == attempt.queueEpoch
            else {
                return false
            }
            return passive.receipt.deliveredOverseerMessageOccurrences.contains(requiredMessage)
        }
        guard let required = attempt.requiredAttentionOccurrence else { return true }
        guard claim.dispatchID == .autoWake(wakeID: wakeID),
              let passive = claim.passive,
              passive.observerEndpoint == attempt.observerEndpoint,
              passive.receipt.queueEpoch == attempt.queueEpoch
        else {
            return false
        }
        return passive.receipt.deliveredAttentionOccurrences.contains(required)
    }

    /// Acquires the actual transport boundary for an auto-wake. Ordinary dispatches pass through.
    /// Providers call this after final prompt composition and immediately before their physical call.
    ///
    /// Classification is by **reserved family first, identity second**, and that order is the whole
    /// fail-closed property. A value that claims `lane.autowake:` but does not parse is refused
    /// rather than waved through: if a constructor and the parser ever disagreed, the `nil` identity
    /// would otherwise take the ordinary-dispatch early return and turn a fenced lane update into an
    /// unfenced provider call with no claim, no provenance row, and no snooze/selection check.
    @discardableResult
    func agentSessionLinkAcquireAutoWakePhysicalDispatch(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) -> Bool {
        let effectiveID = agentSessionLinkEffectiveDispatchID(for: session, dispatchID: dispatchID)
        guard effectiveID.isAutoWakeFamily else {
            session.noteAcceptedTaskInput() // Prior ordinary physical dispatch cannot become routine.
            return true
        }
        guard let wakeID = effectiveID.autoWakeID else { return false }
        guard var attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID
        else { return false }
        if attempt.isPeriodic {
            guard attempt.periodicProducerDispatchID == dispatchID else { return false }
            if attempt.phase == .cancelledBeforeDispatch { return false }
            guard attempt.phase == .preparingDispatch || attempt.phase == .dispatching else { return false }
            if attempt.phase == .preparingDispatch {
                guard agentSessionLinkPeriodicWakeIsEligible(session, endpoint: attempt.observerEndpoint),
                      agentSessionLinkPeriodicPreparationIsUnblocked(session) else { return false }
                if let claim = agentSessionLinkPromptClaimStore.pendingClaim(
                    dispatchID: effectiveID, observerSessionID: attempt.observerEndpoint.sessionID
                ) {
                    // The timer does not need inventory, but an already-reserved supplement
                    // cannot cross the provider boundary while its inventory is withdrawn.
                    guard let context = agentSessionLinkPromptContext(for: session),
                          context.epoch.endpoint == attempt.observerEndpoint else { return false }
                    if claim.hasLinks || claim.passive != nil {
                        guard context.epoch.allowsSupplement, !context.inventory.isEmpty else { return false }
                    } else if let membership = claim.membership {
                        // Closing notices carry no lane data, including when eligibility is suspended.
                        let closingKind: AgentSessionLinkPromptSupplementKind = context.epoch.allowsSupplement ? .revocation : .suspension
                        guard context.inventory.isEmpty, membership.kind == closingKind,
                              membership.linkSetRevision == context.inventory.linkSetRevision else { return false }
                    }
                }
                attempt.phase = .dispatching
                attempt.physicalOutcome = .ambiguous
                session.oversight.pendingAutoWake = attempt
                session.noteMonitorObservationInputsChanged()
            } else {
                session.noteAcceptedTaskInput() // Reentry cannot borrow periodic quiet origin.
            }
            return true
        }
        @MainActor func abandonPendingWake() {
            if let claim = agentSessionLinkPromptClaimStore.pendingClaim(
                dispatchID: effectiveID,
                observerSessionID: attempt.observerEndpoint.sessionID
            ) {
                agentSessionLinkPromptClaimStore.abandon(claim)
            }
            attempt.task?.cancel()
            session.oversight.pendingAutoWake = nil
            requestUIRefresh(tabID: session.tabID)
            agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
        }
        if attempt.phase == .cancelledBeforeDispatch {
            abandonPendingWake()
            return false
        }
        guard attempt.phase == .preparingDispatch || attempt.phase == .dispatching else {
            return false
        }
        if attempt.phase != .dispatching {
            // Keep the producer's identity fenced until its no-call finalizer runs. Automatic
            // queue content remains owed; a manual Wake now is a one-shot and is not requeued.
            if !linkedWakeStartIsCurrent(session, wakeID: wakeID) || agentSelfCompactHoldsWakeAcquisition(session) {
                if let claim = agentSessionLinkPromptClaimStore.pendingClaim(
                    dispatchID: effectiveID,
                    observerSessionID: attempt.observerEndpoint.sessionID
                ) {
                    agentSessionLinkPromptClaimStore.abandon(claim)
                }
                if !attempt.isManual { session.oversight.autoWakeReevaluationOwed = true }
                attempt.phase = .cancelledBeforeDispatch
                session.oversight.pendingAutoWake = attempt
                return false
            }
            // The acceptance fence, evaluated exactly once and only on this side of the transport
            // boundary. A re-entrant acquire for an attempt that is already `dispatching` must not
            // consult it: the physical call may already have happened, so retracting the identity
            // here would report "no call" for a turn the provider is running.
            guard agentSessionLinkAutoWakeAttemptIsStillEligible(attempt, session: session) else {
                abandonPendingWake()
                return false
            }
            guard let claim = agentSessionLinkPromptClaimStore.pendingClaim(
                dispatchID: effectiveID,
                observerSessionID: attempt.observerEndpoint.sessionID
            ) else {
                attempt.task?.cancel()
                session.oversight.pendingAutoWake = nil
                requestUIRefresh(tabID: session.tabID)
                agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
                return false
            }
            guard agentSessionLinkAutoWakeClaimSupportsPhysicalAcquisition(
                claim,
                attempt: attempt,
                session: session
            ) else {
                agentSessionLinkPromptClaimStore.abandon(claim)
                attempt.task?.cancel()
                session.oversight.pendingAutoWake = nil
                requestUIRefresh(tabID: session.tabID)
                agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
                return false
            }
            guard let fingerprint = attempt.wakeFingerprint else { return false }
            if let owner = session.activeRunOwnership, session.isCurrentRunAttemptForCurrentBinding(owner) {
                let mode = session.quietLedger.provider(owner: owner) == .init(agentKind: session.selectedAgent)
                    && claim.observerEndpoint == attempt.observerEndpoint
                    && attempt.admissionBasis == .routineStatusOrOverflow
                    && claim.passive?.receipt.deliveredAttentionOccurrences.isEmpty == true
                    ? claim.routineQuietMode : nil
                session.quietLedger.recordPhysicalDispatch(
                    owner: owner, wakeID: wakeID, routineQuietMode: mode, alreadyAcquired: false, sourceRevision: session.sourceItemsRevision
                )
            }
            attempt.phase = .dispatching
            attempt.attemptedFingerprint = AgentSessionLinkPassiveStatusNotices
                .WakeEligibilityFingerprint(
                    queueEpoch: fingerprint.queueEpoch,
                    // A parked note can still veto dispatch. Only final handoff records messages.
                    edges: fingerprint.edges,
                    attentionOccurrences: claim.passive?.receipt
                        .deliveredAttentionOccurrences ?? [],
                    overseerMessageOccurrences: [],
                    overflowProduced: fingerprint.overflowProduced
                )
            attempt.physicalOutcome = .ambiguous
            let stamp = AgentSessionLinkOversightWakeDispatch(
                observerEndpoint: attempt.observerEndpoint, instant: session.oversight.snoozeClock.now()
            )
            attempt.acquiredInterval = (stamp, session.oversight.routineWakeIntervalDeferral(
                observerEndpoint: attempt.observerEndpoint, now: stamp.instant
            ))
            session.oversight.pendingAutoWake = attempt
            // The interval measures from the transport boundary for notification/manual wakes;
            // periodic wakes return above without stamping it. Both notification routes cross once per
            // attempt: a re-entrant acquire is already `.dispatching` and takes the early return.
            session.oversight.lastOversightWakeDispatch = stamp
            agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(
                endpoint: attempt.observerEndpoint,
                session: session
            )
            session.monitorObservationSignal.send(())
            requestUIRefresh(tabID: session.tabID)
            agentSessionLinkLogAutoWakeGate(
                attempt.observerEndpoint,
                attempt.attemptedFingerprint,
                "dispatching"
            )
        } else if let owner = session.activeRunOwnership, session.isCurrentRunAttemptForCurrentBinding(owner) {
            session.quietLedger.recordPhysicalDispatch(
                owner: owner, wakeID: wakeID, routineQuietMode: nil, alreadyAcquired: true
            )
        }
        return true
    }

    /// Validates a released wake claim against its exact admission basis at provider handoff
    /// (including accepted replay). Fails closed if the attempt's required occurrence was stripped
    /// or is no longer supported by an independently admissible rendered basis.
    func agentSessionLinkWakeClaimSupportsAdmission(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        for session: TabSession,
        isAcceptedReplay: Bool = false,
        overseerMessageWasStripped: Bool = false
    ) -> Bool {
        guard let wakeID = claim.dispatchID.autoWakeID else {
            return false
        }
        guard let attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID
        else {
            // Settled auto-wake auth-recovery replay: the original wake was already accepted and
            // cleared `pendingAutoWake`. If its overseer message was stripped on replay, require
            // another admissible basis; otherwise the accepted lane batch stands.
            guard isAcceptedReplay, claim.passive != nil else {
                return false
            }
            if overseerMessageWasStripped {
                return agentSessionLinkSettledStrippedReplaySupportsAdmission(
                    claim,
                    for: session
                )
            }
            return true
        }
        if attempt.isPeriodic {
            return true
        }
        if isAcceptedReplay {
            guard let passive = claim.passive,
                  passive.observerEndpoint == attempt.observerEndpoint,
                  passive.receipt.queueEpoch == attempt.queueEpoch
            else {
                return false
            }
            if let requiredMessage = attempt.requiredOverseerMessageOccurrence {
                if !session.isExcludedFromOverseerMessages,
                   claim.overseerMessage?.occurrence == requiredMessage,
                   passive.receipt.deliveredOverseerMessageOccurrences.contains(requiredMessage)
                {
                    return true
                }
                // Required message was stripped or excluded: only another independently admissible
                // rendered basis may justify this replay.
                return agentSessionLinkAutoWakeClaimSupportsPhysicalAcquisition(
                    claim, attempt: attempt, session: session
                )
            }
            if let requiredAttention = attempt.requiredAttentionOccurrence {
                if passive.receipt.deliveredAttentionOccurrences.contains(requiredAttention) {
                    return true
                }
                return agentSessionLinkAutoWakeClaimSupportsPhysicalAcquisition(
                    claim, attempt: attempt, session: session
                )
            }
            return true
        }
        return agentSessionLinkAutoWakeClaimSupportsPhysicalAcquisition(
            claim, attempt: attempt, session: session
        )
    }

    /// Evaluates whether the remaining passive payload of a settled accepted wake still has an
    /// independent live admission basis after its overseer message was stripped on replay.
    ///
    /// Recovery of an already-accepted dispatch is gated by queue epoch, live lane
    /// membership/selection, active snooze, and immutable claim evidence (status eligibility and
    /// unattributed overflow) — never by the original dispatch's own interval stamp or by current
    /// unacknowledged overflow queue debt that acceptance already receipted.
    private func agentSessionLinkSettledStrippedReplaySupportsAdmission(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        for session: TabSession
    ) -> Bool {
        guard let passive = claim.passive,
              let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: passive.observerEndpoint),
              passive.receipt.queueEpoch == snapshot.queueEpoch,
              let context = agentSessionLinkPromptContext(for: session),
              context.epoch.endpoint == passive.observerEndpoint,
              context.epoch.allowsSupplement
        else {
            return false
        }
        let lanesByReference = agentSessionLinkAutoWakeLanesByReference(snapshot)
        let hasAttentionBasis = passive.receipt.deliveredAttentionOccurrences.contains { occurrence in
            guard occurrence.queueEpoch == snapshot.queueEpoch,
                  let lane = lanesByReference[occurrence.reference]
            else {
                return false
            }
            return context.inventory.items.contains {
                $0.targetSessionID == lane.targetSessionID
                    && $0.reference == occurrence.reference
            }
        }
        if hasAttentionBasis {
            return true
        }
        let selectedLanes = agentSessionLinkLiveSelectedAutoWakeLanes(snapshot, session: session)
        let snoozedReferences = session.oversight.activeSnoozedReferences(
            observerEndpoint: passive.observerEndpoint
        )
        for delivered in passive.receipt.deliveredStatuses {
            guard delivered.isRoutineWakeEligible,
                  selectedLanes[delivered.reference] != nil,
                  !snoozedReferences.contains(delivered.reference)
            else {
                continue
            }
            if context.inventory.items.contains(where: {
                $0.targetSessionID == delivered.targetEndpoint.sessionID
                    && ($0.reference == nil || $0.reference == delivered.reference)
            }) {
                return true
            }
        }
        return snapshot.linkSetRevision == context.inventory.linkSetRevision
            && passive.includesUnattributedOverflow
            && agentSessionLinkAllLiveLanesAdmitUnattributedOverflow(
                snapshot,
                selectedLanes: selectedLanes,
                snoozedReferences: snoozedReferences
            )
    }

    /// Revalidates the purposeful-attention exception against the immutable rendered claim and the
    /// exact current grant at the physical transport boundary.
    ///
    /// If the required occurrence disappeared after composition, only another basis that was both
    /// rendered in this same claim and remains independently admissible may save the call. Newly
    /// absorbed queue state is intentionally insufficient: it belongs to the owed reevaluation.
    private func agentSessionLinkAutoWakeClaimSupportsPhysicalAcquisition(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        attempt: AgentSessionLinkAutoWakeAttempt,
        session: TabSession
    ) -> Bool {
        guard claim.dispatchID == .autoWake(wakeID: attempt.wakeID),
              let passive = claim.passive,
              passive.observerEndpoint == attempt.observerEndpoint,
              passive.receipt.queueEpoch == attempt.queueEpoch,
              let snapshot = agentSessionLinkCurrentPassiveSnapshot(
                  for: attempt.observerEndpoint
              ),
              let context = agentSessionLinkPromptContext(for: session),
              context.epoch.endpoint == attempt.observerEndpoint,
              context.epoch.allowsSupplement
        else {
            return false
        }
        let lanesByReference = agentSessionLinkAutoWakeLanesByReference(snapshot)
        // Under the reservation's own basis, so the fence asks what admission asked. A manual attempt
        // still requires rendered content that is live under exact current membership.
        let currentAdmission = agentSessionLinkAutoWakeAdmission(
            snapshot,
            session: session,
            endpoint: attempt.observerEndpoint,
            basis: attempt.admissionBasis,
            acquiredAttempt: attempt.phase == .dispatching ? attempt : nil
        )
        if let requiredMessage = attempt.requiredOverseerMessageOccurrence {
            if !session.isExcludedFromOverseerMessages,
               passive.receipt.deliveredOverseerMessageOccurrences.contains(requiredMessage),
               agentSessionLinkOverseerMessageOccurrenceIsLive(
                   requiredMessage,
                   snapshot: snapshot,
                   inventory: context.inventory,
                   lanesByReference: lanesByReference
               )
            {
                return true
            }
        }
        if let required = attempt.requiredAttentionOccurrence {
            if passive.receipt.deliveredAttentionOccurrences.contains(required),
               agentSessionLinkAttentionOccurrenceIsLive(
                   required,
                   snapshot: snapshot,
                   inventory: context.inventory,
                   lanesByReference: lanesByReference
               )
            {
                return true
            }
        }

        // A rendered overseer message is an independent exact-lane basis only when Computer Use
        // is not armed and it was not already parked in failure suppression. A newer unrendered
        // message is absent from the receipt and therefore cannot justify an older dispatch.
        if !session.isExcludedFromOverseerMessages {
            let unsuppressedMessageOccurrences = Set(currentAdmission.admittingOverseerMessageOccurrences)
            if passive.receipt.deliveredOverseerMessageOccurrences.contains(where: { occurrence in
                unsuppressedMessageOccurrences.contains(occurrence)
                    && agentSessionLinkOverseerMessageOccurrenceIsLive(
                        occurrence,
                        snapshot: snapshot,
                        inventory: context.inventory,
                        lanesByReference: lanesByReference
                    )
            }) {
                return true
            }
        }

        // A rendered attention occurrence is an independent exact-lane basis only when it was not
        // already part of the failure parked in suppression. Routine Auto-wake selection and the
        // exact lane's snooze are deliberately irrelevant, while grant identity is not. A
        // post-composition successor is absent from the receipt and therefore cannot qualify here.
        let unsuppressedAttentionOccurrences = Set(
            currentAdmission.unsuppressedAdmittingAttentionOccurrences(
                suppressed: session.oversight.suppressedWakeFingerprint
            )
        )
        if passive.receipt.deliveredAttentionOccurrences.contains(where: { occurrence in
            unsuppressedAttentionOccurrences.contains(occurrence)
                && agentSessionLinkAttentionOccurrenceIsLive(
                    occurrence,
                    snapshot: snapshot,
                    inventory: context.inventory,
                    lanesByReference: lanesByReference
                )
        }) {
            return true
        }

        guard (attempt.requiredAttentionOccurrence == nil && attempt.requiredOverseerMessageOccurrence == nil)
            || !currentAdmission.ordinaryAdmissionBasisIsSuppressed(
                fingerprint: snapshot.wakeEligibilityFingerprint,
                suppressed: session.oversight.suppressedWakeFingerprint
            )
        else {
            // The rendered status/overflow shape is exactly the previously failed one. Purposeful
            // attention/message was the only exact structural change that re-armed this attempt, so
            // losing or omitting it cannot let the suppressed ordinary basis call the provider again.
            return false
        }

        // Only a rendered row from a routine-admitting lane is a basis. Every other rendered status
        // row is a hitchhiker — delivered because the batch is immutable, but never the reason the
        // provider gets called.
        let hasRenderedStatusBasis = passive.receipt.deliveredStatuses.contains { delivered in
            guard let entry = snapshot.entries.first(where: {
                $0.reference == delivered.reference
                    && $0.toStatus == delivered.toStatus
            }),
                currentAdmission.routineLaneAdmits(entry.reference), attempt.isManual || entry.isRoutineWakeEligible
            else {
                return false
            }
            // A same-status metadata refresh advances receipt sequencing but preserves the status
            // occurrence fingerprint. The purposeful-attention fence must not turn that pre-existing
            // status behavior into a definite no-call merely because the rendered line gained
            // fresher presentation detail.
            return context.inventory.items.contains {
                $0.targetSessionID == entry.targetSessionID
                    && ($0.reference == nil || $0.reference == entry.reference)
            }
        }
        if hasRenderedStatusBasis {
            return true
        }

        return snapshot.linkSetRevision == context.inventory.linkSetRevision
            && passive.includesUnattributedOverflow
            && currentAdmission.overflowAloneMayWake
    }

    /// The single exact-current-lane predicate shared by admission and physical liveness.
    func agentSessionLinkOverseerMessageMatchesExactCurrentLane(
        _ message: AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        lanesByReference: [
            DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane
        ]
    ) -> Bool {
        guard message.occurrence.queueEpoch == snapshot.queueEpoch,
              message.observerEndpoint == snapshot.observerEndpoint,
              let lane = lanesByReference[message.reference]
        else {
            return false
        }
        return lane.targetEndpoint == message.sourceEndpoint
            && lane.targetSessionID == message.sourceSessionID
    }

    private func agentSessionLinkOverseerMessageOccurrenceIsLive(
        _ occurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        inventory: AgentSessionLinkPromptInventory,
        lanesByReference: [
            DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane
        ]
    ) -> Bool {
        guard let message = snapshot.overseerMessages.first(where: { $0.occurrence == occurrence }),
              agentSessionLinkOverseerMessageMatchesExactCurrentLane(
                  message,
                  snapshot: snapshot,
                  lanesByReference: lanesByReference
              )
        else {
            return false
        }
        return inventory.items.contains {
            $0.targetSessionID == message.sourceSessionID && $0.reference == message.reference
        }
    }

    func agentSessionLinkAttentionRequestMatchesExactCurrentLane(
        _ request: AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        lanesByReference:
        [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane]
    ) -> Bool {
        guard request.occurrence.queueEpoch == snapshot.queueEpoch,
              let lane = lanesByReference[request.reference]
        else {
            return false
        }
        return lane.targetEndpoint == request.targetEndpoint
            && lane.targetSessionID == request.targetSessionID
    }

    private func agentSessionLinkAttentionOccurrenceIsLive(
        _ occurrence: AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        inventory: AgentSessionLinkPromptInventory,
        lanesByReference:
        [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane]
    ) -> Bool {
        guard let request = snapshot.attentionRequests.first(where: {
            $0.occurrence == occurrence
        }),
            agentSessionLinkAttentionRequestMatchesExactCurrentLane(
                request,
                snapshot: snapshot,
                lanesByReference: lanesByReference
            )
        else {
            return false
        }
        return inventory.items.contains {
            $0.reference == request.reference
                && $0.targetSessionID == request.targetSessionID
        }
    }

    /// Overlapping handoffs share one wake. A later refusal cannot retract an earlier release.
    func agentSessionLinkReconcileReleasedWakeMessages(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID,
        finalized: AgentSessionLinkOutboundPromptClaim?,
        released: AgentSessionLinkProviderInputRelease.ReleasedDispatchContext
    ) {
        guard !released.mustAbortDispatch, let claim = released.claim,
              let receipt = claim.passive?.receipt, !receipt.deliveredOverseerMessageOccurrences.isEmpty,
              sessions[session.tabID] === session,
              var attempt = pendingWakeForPhysicalDispatch(session: session, dispatchID: dispatchID),
              attempt.phase == .dispatching, let fingerprint = attempt.attemptedFingerprint,
              receipt.queueEpoch == fingerprint.queueEpoch,
              agentSessionLinkObserverEndpoint(tabID: session.tabID) == attempt.observerEndpoint,
              let finalized, finalized.dispatchID == .autoWake(wakeID: attempt.wakeID),
              finalized.observerEndpoint == attempt.observerEndpoint,
              claim.dispatchID == finalized.dispatchID, claim.observerEndpoint == attempt.observerEndpoint
        else { return }
        var occurrences = fingerprint.overseerMessageOccurrences
        for occurrence in receipt.deliveredOverseerMessageOccurrences where !occurrences.contains(occurrence) {
            occurrences.append(occurrence)
        }
        guard occurrences.count != fingerprint.overseerMessageOccurrences.count else { return }
        attempt.attemptedFingerprint = .init(
            queueEpoch: fingerprint.queueEpoch,
            edges: fingerprint.edges,
            attentionOccurrences: fingerprint.attentionOccurrences,
            overseerMessageOccurrences: occurrences,
            overflowProduced: fingerprint.overflowProduced
        )
        session.oversight.pendingAutoWake = attempt
    }

    private func pendingWakeForPhysicalDispatch(
        session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID
    ) -> AgentSessionLinkAutoWakeAttempt? {
        guard commands.isAvailable() else { return nil }
        let effectiveID = agentSessionLinkEffectiveDispatchID(for: session, dispatchID: dispatchID)
        guard let wakeID = effectiveID.autoWakeID,
              let attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID else { return nil }
        return attempt
    }

    /// Settles a prepared wake when the provider path definitively exits before its transport call.
    ///
    /// Idempotent by wake identity. It installs no failure suppression, because the provider received
    /// nothing and the lane batch remains owed.
    func agentSessionLinkRecordPhysicalDispatchNotAttempted(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) {
        session.oversight.releaseOverseerMessages(for: dispatchID)
        guard let attempt = pendingWakeForPhysicalDispatch(session: session, dispatchID: dispatchID),
              attempt.phase != .dispatching,
              attempt.physicalOutcome == .notAttempted
        else {
            return
        }
        if attempt.isPeriodic, attempt.periodicProducerDispatchID != dispatchID { return }
        attempt.task?.cancel()
        session.oversight.pendingAutoWake = nil
        session.monitorObservationSignal.send(())
        requestUIRefresh(tabID: session.tabID)
        agentSessionLinkLogAutoWakeGate(
            attempt.observerEndpoint,
            attempt.wakeFingerprint,
            "settled.notAttempted"
        )
        agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
    }

    /// An exact acquired provider-switch dispatch was refused before its transport write.
    /// Keep the wake identity until run settlement; no ambiguous suppression is warranted.
    func agentSessionLinkMarkAcquiredWakeUnwritten(session: TabSession, effectiveID: AgentSessionLinkPromptDispatchID) {
        guard let wakeID = effectiveID.autoWakeID,
              var attempt = session.oversight.pendingAutoWake, attempt.wakeID == wakeID,
              attempt.phase == .dispatching, attempt.physicalOutcome == .ambiguous,
              !attempt.isPeriodic || attempt.periodicProducerDispatchID == effectiveID
        else { return }
        // The physical sender releases its own reservation before recovery.
        // This logical wake can still have a different writer in flight.
        attempt.physicalOutcome = .notAttempted
        session.oversight.pendingAutoWake = attempt
        session.noteMonitorObservationInputsChanged()
    }

    func agentSessionLinkRecordPhysicalDispatchFailure(
        for session: TabSession,
        dispatchID: AgentSessionLinkPromptDispatchID
    ) {
        session.oversight.releaseOverseerMessages(for: dispatchID)
        guard let attempt = pendingWakeForPhysicalDispatch(session: session, dispatchID: dispatchID),
              attempt.physicalOutcome == .ambiguous
        else {
            return
        }
        // Periodic producers may still enter the existing Codex fallback/auth recovery path.
        // Keep their identity until acceptance or proven producer settlement, without suppression.
        if attempt.isPeriodic { return }
        agentSessionLinkSettleAmbiguousAutoWake(attempt, session: session)
    }

    /// A notification may wait through an internal cancellation (such as changing execution location).
    /// Fence its actual producer, not that earlier reservation. Explicit Stop retracts pre-preparation
    /// attempts; once preparation starts, this fence is immutable across every provider suspension.
    func agentSessionLinkPrepareAutoWakeDispatch(
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentDirectRunStartOptions? {
        guard let session = sessions[endpoint.tabID],
              var attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID,
              attempt.observerEndpoint == endpoint,
              !attempt.isPeriodic,
              attempt.phase == .scheduled || attempt.phase == .awaitingSettlement
        else { return nil }
        let stopFence = AgentRunStartStopFence(session: session)
        attempt.routineQuietCandidate = attempt.admissionBasis == .routineStatusOrOverflow
            && agentSessionLinkAutoWakeRoute(session, refusalPhase: attempt.phase) == .idleFollowUp
        attempt.phase = .preparingDispatch
        attempt.attemptedFingerprint = nil
        attempt.physicalOutcome = .notAttempted
        session.oversight.pendingAutoWake = attempt
        return .laneUpdate(wakeID: wakeID, stopFence: stopFence)
    }

    func agentSessionLinkAwaitPhysicalDispatchSettlement(
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async {
        // This is the sole preparation finalizer. It must observe cancellation intent even when its
        // task was cancelled by an older caller, so termination is driven by explicit settlement.
        while true {
            guard let session = sessions[endpoint.tabID],
                  let attempt = session.oversight.pendingAutoWake,
                  attempt.wakeID == wakeID,
                  attempt.observerEndpoint == endpoint
            else { return }

            if attempt.isPeriodic {
                if agentSessionLinkPeriodicProducerHasSettled(session) {
                    await attempt.periodicProducerTask?.value
                    guard session.oversight.pendingAutoWake?.wakeID == wakeID,
                          agentSessionLinkPeriodicProducerHasSettled(session) else { continue }
                    attempt.task?.cancel()
                    session.oversight.pendingAutoWake = nil
                    session.noteMonitorObservationInputsChanged()
                    agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
                    return
                }
                for await _ in session.monitorReadinessChangePublisher.values {
                    break
                }
                continue
            }
            if attempt.phase == .cancelledBeforeDispatch {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
                agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
                return
            }
            switch attempt.physicalOutcome {
            case .accepted:
                return
            case .notAttempted where !session.runState.isActive:
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
                agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
                return
            case .ambiguous where !session.runState.isActive:
                agentSessionLinkSettleAmbiguousAutoWake(attempt, session: session)
                return
            case .notAttempted, .ambiguous:
                // The run still owns preparation/call settlement. Await the next readiness or
                // physical-boundary publication; cancellation tears down this exact subscription.
                for await _ in session.monitorReadinessChangePublisher.values {
                    break
                }
            }
        }
    }

    private func agentSessionLinkSuppressWake(
        _ fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
        attempt: AgentSessionLinkAutoWakeAttempt,
        session: TabSession
    ) {
        guard let fingerprint else { return }
        session.oversight.suppressWake(fingerprint, producerWakeID: attempt.wakeID)
        guard !fingerprint.overseerMessageOccurrences.isEmpty else { return }
        let pending = agentSessionLinkCurrentPassiveSnapshot(for: attempt.observerEndpoint)?.overseerMessages ?? []
        session.oversight.reconcileOverseerMessageSuppression(
            pending: pending.map(\.occurrence), suppressing: fingerprint.overseerMessageOccurrences
        )
    }

    private func agentSessionLinkSettleAmbiguousAutoWake(
        _ attempt: AgentSessionLinkAutoWakeAttempt,
        session: TabSession
    ) {
        attempt.task?.cancel()
        session.oversight.pendingAutoWake = nil
        // The provider may have accepted the turn, so the structural shape it was attempted under
        // stays suppressed. Nothing durable changes here: the lane receipt intentionally remains
        // owed, and there is no session state an ambiguous outcome could truthfully write.
        // A manual retry bypasses automatic suppression without replacing that policy state.
        if !attempt.isPeriodic, !attempt.isManual {
            agentSessionLinkSuppressWake(attempt.attemptedFingerprint, attempt: attempt, session: session)
        }
        session.noteMonitorObservationInputsChanged()
        requestUIRefresh(tabID: session.tabID)
        agentSessionLinkLogAutoWakeGate(
            attempt.observerEndpoint,
            attempt.attemptedFingerprint,
            "settled.ambiguous"
        )
        agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
    }

    /// Replays exactly one queue evaluation that could not be scheduled while an attempt owned the
    /// provider-preparation/transport boundary.
    ///
    /// The marker is cleared before re-entry. Any successor publication arriving during the replay
    /// either schedules normally or records a fresh debt against its own non-schedulable attempt.
    func agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: TabSession) {
        guard session.oversight.autoWakeReevaluationOwed else { return }
        session.oversight.autoWakeReevaluationOwed = false
        guard sessions[session.tabID] === session,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint)
        else {
            return
        }
        agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
    }

    /// Reconcile only live runtime members on the settings edge, never during presentation.
    func agentSessionLinkAutomaticWakePauseDidChange(_ paused: Bool) {
        for session in sessions.values {
            session.oversight.invalidatePeriodicIdleSpan()
            if paused, let attempt = session.oversight.pendingAutoWake, !attempt.isManual {
                cancelAgentSessionLinkAutoWake(for: attempt.observerEndpoint, reason: .settingDisabled)
            }
            guard commands.isAvailable(), scope?.isRetiring == false,
                  let sessionID = session.activeAgentSessionID,
                  session.oversight.periodicIdleWakeEnabled || agentSessionLinkPassiveNoticesBySessionID[sessionID] != nil,
                  let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID)
            else { continue }
            if paused {
                if session.oversight.snoozeDeadlineTask != nil {
                    agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(endpoint: endpoint, session: session)
                }
            } else {
                if let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint) {
                    agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
                }
                if session.oversight.periodicIdleWakeEnabled {
                    agentSessionLinkReconcilePeriodicWake(for: endpoint)
                }
            }
        }
    }

    /// Re-drives this observer's already-published passive snapshot through the ordinary Auto-wake
    /// entry point, without changing anything about the queue.
    ///
    /// Used after a Codex session-link catalog repair leaves the session cold. The repair retires the
    /// process run, so `agentSessionLinkPromptContext`'s existing cold-bootstrap exception
    /// (`session.runID == nil`) can finally admit the unchanged snapshot that the stale false catalog
    /// had been blocking. Every ordinary gate — routine selection, purposeful attention, snooze,
    /// suppression, authority, budget, physical acquisition — still decides whether a turn starts.
    ///
    /// It deliberately creates no second queue, moves no queue revision, writes no receipt, does not
    /// manufacture `agentSessionLinkAutoWakeReevaluationOwed` (that debt belongs to publications an
    /// attempt absorbed), and never polls for readiness.
    func agentSessionLinkRedriveCurrentPassiveSnapshot(for session: TabSession) {
        guard sessions[session.tabID] === session,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint)
        else {
            return
        }
        agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
    }

    /// Records one physically accepted auto-wake, in the order the plan requires.
    ///
    /// Called from the shared claim-acceptance path, so every provider family reaches it through the
    /// physical-acceptance signal it already reports and no acceptance boundary moves earlier.
    ///
    /// The wake is identified by the **claim**, not by whatever the session happens to hold when the
    /// provider signals. `dispatchID` was stamped `lane.autowake:<wakeID>` when the claim was
    /// reserved, so a late acceptance from a superseded wake cannot settle the current one, and an
    /// ordinary turn that merely happened to carry a lane batch is not a wake at all.
    func agentSessionLinkRecordAcceptedAutoWake(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        acceptedAt: Date = Date(),
        markerPlacement: AgentSessionLinkHostMarkerPlacement? = nil
    ) {
        guard let wakeID = claim.dispatchID.autoWakeID,
              let endpoint = claim.passive?.observerEndpoint,
              let session = sessions[endpoint.tabID],
              agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              session.permitsBoundOperationAndSave,
              !session.liveItemIDs.contains(wakeID)
        else {
            return
        }
        // Matched by wake ID alone. A late acceptance that arrives after a local user submission is
        // still truthful — it appends its one provenance row — and there is no session state left
        // for it to overwrite.
        if var acceptedAttempt = session.oversight.pendingAutoWake,
           acceptedAttempt.wakeID == wakeID
        {
            acceptedAttempt.physicalOutcome = .accepted
            acceptedAttempt.task?.cancel()
            session.oversight.pendingAutoWake = nil
        }
        // Acceptance's receipt is applied immediately after this callback and republishes whatever
        // the immutable claim did not consume, so replaying before that receipt would duplicate the
        // attempted batch. The receipt publication owns this one settlement path.
        if session.oversight.pendingAutoWake == nil { session.oversight.autoWakeReevaluationOwed = false }
        session.oversight.clearWakeSuppression(ifProducedBy: wakeID)
        agentSessionLinkClearWaitingOnAfterAcceptedTurn(session)
        // Attribution comes from the claim — the immutable batch the provider actually accepted — and
        // never from live links, live selection, or current snooze state. Snoozed and unselected
        // hitchhikers therefore appear because they were *rendered*, and a rename or unlink after
        // construction cannot change what the row says.
        let marker = AgentChatItem.laneUpdateAutoWake(
            wakeID: wakeID,
            acceptedAt: acceptedAt,
            sequenceIndex: session.nextSequenceIndex,
            displayAttribution: claim.passive?.displayAttribution
        )
        guard marker.id == wakeID,
              session.appendAcceptedHostMarker(marker, placement: markerPlacement)
        else { return }
        AgentSessionLinkRuntimeBridge.shared.recordAcceptedWake(claim, at: acceptedAt)
        session.isDirty = true
        requestUIRefresh(tabID: endpoint.tabID)
        scheduleSave(for: endpoint.tabID)
    }

    /// Delivers one lane update into an already-waiting run's one-shot instruction continuation.
    ///
    /// The cheaper of the two routes and the correct one here: the run is already in flight and is
    /// asking what to do next, so starting a second run alongside it would be both wasteful and a
    /// race. Successful `resume(returning:)` is the physical acceptance boundary, exactly as it is
    /// for an ordinary instruction — no new acceptance point is introduced.
    ///
    /// It resumes with a lane origin and no user text, so nothing downstream can mistake it for the
    /// user's answer: no `.user` row, no `lastUserMessageAt` move, no handoff consumption.
    private func agentSessionLinkResumeWaitingContinuationForAutoWake(
        claim: AgentSessionLinkOutboundPromptClaim,
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
              session.oversight.pendingAutoWake?.wakeID == wakeID,
              agentSessionLinkAutoWakeRoute(session) == .waitingContinuation
        else {
            return
        }
        func cancelOriginalWake(_ reason: AgentSessionLinkAutoWakeCancellationReason) {
            guard agentSessionLinkAutoWakeSession(for: endpoint) === session,
                  session.oversight.pendingAutoWake?.wakeID == wakeID else { return }
            cancelAgentSessionLinkAutoWake(for: endpoint, reason: reason)
        }
        guard let command = instructionCommand(for: session), let waitID = session.instructionWaitID,
              ownsInstructionWait(command: command, waitID: waitID)
        else {
            cancelOriginalWake(.eligibilityLost)
            return
        }
        let proof = await agentSessionLinkProveProviderInput(for: session, claim: claim)
        guard linkedWakeStartIsCurrent(session, wakeID: wakeID) else {
            abandonAgentSessionLinkPromptClaim(claim)
            agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: claim.dispatchID)
            return
        }
        guard ownsInstructionWait(command: command, waitID: waitID),
              agentSessionLinkAutoWakeSession(for: endpoint) === session,
              session.oversight.pendingAutoWake?.wakeID == wakeID,
              agentSessionLinkAutoWakeRoute(session) == .waitingContinuation
        else {
            cancelOriginalWake(.eligibilityLost)
            return
        }
        guard !Task.isCancelled else {
            // Retire preparation through its existing owner. A bare return leaves the
            // cancelled task waiting for a physical attempt that must never happen.
            cancelOriginalWake(.eligibilityLost)
            return
        }
        // A .sending marker already owned by this live run means the handover is in flight on the
        // very turn this continuation resumes; refusing here would deadlock the wake's own turn.
        let switchInFlightOnActiveRun = AgentSessionLinkDeliveryReadiness.providerSwitchIsInFlightOnActiveRun(session)
        if !switchInFlightOnActiveRun, case .failure = await providerSwitchSendAdmission(
            session: session, input: claim.fragment, skipsAugmentation: true,
            inputAlreadyIncludesSupplement: true, autoWakeID: wakeID,
            isCurrent: { self.ownsInstructionWait(command: command, waitID: waitID)
                && self.agentSessionLinkAutoWakeSession(for: endpoint) === session
                && self.linkedWakeStartIsCurrent(session, wakeID: wakeID)
                && self.agentSessionLinkAutoWakeRoute(session) == .waitingContinuation
            }
        ) {
            abandonAgentSessionLinkPromptClaim(claim)
            agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: claim.dispatchID)
            return
        }
        guard ownsInstructionWait(command: command, waitID: waitID),
              agentSessionLinkAutoWakeSession(for: endpoint) === session,
              session.oversight.pendingAutoWake?.wakeID == wakeID
        else {
            cancelOriginalWake(.eligibilityLost)
            return
        }
        // This continuation carries the wake, not the handover already owned by its active run.
        // Preserve that bound handover proof while acquiring the wake through its own fence.
        let acquired = switchInFlightOnActiveRun
            ? agentSessionLinkAcquireAutoWakePhysicalDispatch(for: session, dispatchID: claim.dispatchID)
            : agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: claim.dispatchID)
        guard acquired else { return }
        // The continuation is also a physical acceptance boundary. Carry the note first, just as
        // native/ACP provider sends do; never consume either receipt before the resume succeeds.
        let carry = AgentSelfCompactParkedPrefix.prepare(claim.fragment, session: session) {}
        // markAttempted moves the note out of parked state; freeze its existing prefix first.
        let undecoratedPrefix = carry.dispatchID.flatMap { _ in session.selfCompactState.parkedNote?.frame } ?? ""
        if let noteID = carry.dispatchID {
            guard AgentSelfCompactParkedPrefix.markAttempted(noteID, session: session) else { return }
        }
        let accepted = resumeWaitingInstructionContinuation(
            command: command, waitID: waitID,
            providerText: carry.text,
            claim: claim,
            origin: .laneUpdateAutoWake(wakeID: wakeID),
            inputProof: proof,
            undecoratedProviderText: undecoratedPrefix
        )
        if let noteID = carry.dispatchID {
            if accepted {
                AgentSelfCompactParkedPrefix.markAccepted(noteID, session: session)
            } else {
                var state = session.selfCompactState
                _ = state.noteDefinitivelyNotAttempted(noteID)
                session.selfCompactState = state
            }
            scheduleSave(for: session)
        }
    }
}
