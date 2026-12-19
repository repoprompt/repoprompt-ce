import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore

extension AgentSessionLinkExecutionRuntime {
    // MARK: - Routine wake interval

    /// The interval deadline that currently owes one reevaluation for this observer.
    ///
    /// Evaluated under *automatic* policy even while a manual attempt occupies the slot: the question
    /// is when routine content may next wake the observer.
    private func agentSessionLinkRoutineIntervalDeferral(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession
    ) -> ContinuousClock.Instant? {
        guard let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint),
              snapshot.isDeliverable,
              snapshot.hasDeliverableContent
        else {
            return nil
        }
        let admission = agentSessionLinkAutoWakeAdmission(
            snapshot,
            session: session,
            endpoint: endpoint
        )
        return admission.routineDeferralOwingReevaluation(
            fingerprint: snapshot.wakeEligibilityFingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint,
            promptEligible: {
                agentSessionLinkPromptContext(for: session)?.epoch.allowsSupplement == true
            }
        )
    }

    /// Re-evaluates one observer after its routine-interval preference changed.
    ///
    /// The same shape every other policy change uses: fence an attempt the change made ineligible,
    /// then replay exactly one evaluation of the retained snapshot. It fabricates no snapshot and
    /// clears no suppression; with nothing published it only re-arms the shared deadline.
    func agentSessionLinkNoteRoutineWakeIntervalChanged(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint) else { return }
        agentSessionLinkFenceAutoWakeSelectionChange(for: endpoint)
        guard let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint) else {
            agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(endpoint: endpoint, session: session)
            return
        }
        agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
    }

    // MARK: - Wake now

    /// Why the user's `Wake now` cannot run right now, or `nil` when it can.
    ///
    /// One predicate behind both the button and the countdown, so the dashboard cannot offer a wake
    /// the coordinator would refuse. Reads live state only.
    private func agentSessionLinkWakeNowRefusal(
        session: TabSession,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentMonitorWakeNowRefusal? {
        if session.claudeContextBlocksAutoWake { return .claudeSizeFailure }
        guard let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint),
              snapshot.isDeliverable,
              snapshot.hasDeliverableContent
        else {
            return .noPendingUpdates
        }
        // Including a tombstone: the slot is the single reservation, and a manual request must never
        // promote, replace, or race the identity that fences an in-flight provider call.
        if session.oversight.pendingAutoWake != nil { return .alreadyWaking }
        guard agentSessionLinkAutoWakeRoute(session) != nil else { return .sessionBusy }
        guard agentSessionLinkPromptContext(for: session)?.epoch.allowsSupplement == true else {
            return .notReady
        }
        guard agentSessionLinkAutoWakeAdmission(
            snapshot,
            session: session,
            endpoint: endpoint,
            basis: .manual
        ).hasAdmissionBasis else {
            return .noPendingUpdates
        }
        return nil
    }

    /// Reserves one manual wake for pending updates, or explains why it cannot.
    ///
    /// Changes no preference: selection, snoozes, the interval, and the stored failure fingerprint
    /// are read and never written. `.scheduled` means a reservation was accepted, not that a provider
    /// call happened.
    @discardableResult
    func agentSessionLinkRequestManualWakeNow(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentMonitorWakeNowOutcome {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint) else {
            return .refused(.observerUnavailable)
        }
        if let refusal = agentSessionLinkWakeNowRefusal(session: session, endpoint: endpoint) {
            return .refused(refusal)
        }
        guard let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint) else {
            return .refused(.noPendingUpdates)
        }
        agentSessionLinkReserveAutoWakeAttempt(
            basis: .manual,
            snapshot: snapshot,
            endpoint: endpoint,
            session: session
        )
        session.monitorObservationSignal.send(())
        requestUIRefresh(tabID: endpoint.tabID)
        return .scheduled
    }

    /// The dashboard's read-only view of this observer's pending queue.
    ///
    /// Presentation only: it receipts, baselines, and removes nothing, and never re-enters the wake
    /// pipeline.
    func agentSessionLinkPendingUpdatesProjection(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        outbound: [AgentMonitorPillProps.Outbound]
    ) -> AgentMonitorPendingUpdates {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint) else {
            return AgentMonitorPendingUpdates.unavailable
        }
        let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint)
        let refusal = agentSessionLinkWakeNowRefusal(session: session, endpoint: endpoint)
        return AgentMonitorPendingUpdates.make(
            snapshot: snapshot,
            outbound: outbound,
            wakeNowRefusal: refusal,
            routineWakeDeferredUntil: agentSessionLinkRoutineWakeDeferredUntil(
                endpoint: endpoint,
                session: session,
                snapshot: snapshot,
                refusal: refusal
            )
        )
    }

    /// The wall-clock instant the countdown may name, or `nil` when no countdown would be truthful.
    ///
    /// Requires that `Wake now` would be accepted, that no attention occurrence is pending (it would
    /// admit immediately), and that the deadline is still ahead. Derived from the monotonic remainder
    /// against wall time like the snooze projection, so a clock change moves only the display.
    private func agentSessionLinkRoutineWakeDeferredUntil(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?,
        refusal: AgentMonitorWakeNowRefusal?
    ) -> Date? {
        guard refusal == nil,
              let snapshot,
              snapshot.attentionRequests.isEmpty,
              snapshot.overseerMessages.isEmpty || session.isExcludedFromOverseerMessages,
              let deadline = agentSessionLinkRoutineIntervalDeferral(
                  endpoint: endpoint,
                  session: session
              )
        else {
            return nil
        }
        let clock = session.oversight.snoozeClock
        let remaining = clock.now().duration(to: deadline)
        guard remaining > .zero else { return nil }
        let components = remaining.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        // Quantized to a whole second so two reads a few milliseconds apart do not produce unequal
        // props and repaint the dashboard for nothing.
        return Date(timeIntervalSince1970: (clock.wallNow().timeIntervalSince1970 + seconds).rounded())
    }

    // MARK: - Auto-wake snooze

    /// Pure, observational read of one exact lane's snooze.
    ///
    /// It removes nothing, arms nothing, publishes nothing, and never re-enters the wake pipeline. An
    /// elapsed record answers `success(nil)`: expiry is decided by the monotonic deadline, not by
    /// whether bookkeeping has caught up.
    func agentSessionLinkAutoWakeSnoozeProjection(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference
    ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint) else {
            return .failure(.observerUnavailable)
        }
        let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint)
        if let snapshot,
           let lane = snapshot.autoWakeLanes.first(where: { $0.reference == expectedReference }),
           lane.targetSessionID != targetSessionID
        {
            return .failure(.staleReference)
        }
        let clock = session.oversight.snoozeClock
        let key = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: endpoint,
            reference: expectedReference
        )
        return .success(AgentSessionLinkAutoWakeSnoozeProjection.make(
            record: session.oversight.autoWakeSnoozes[key],
            now: clock.now(),
            wallNow: clock.wallNow()
        ))
    }

    /// Applies one set/extend/clear to the exact observer incarnation that owns the policy.
    ///
    /// The mutation is observer-local by construction. It never applies a receipt, removes or
    /// baselines a passive entry, mutates durable Auto-wake selection, touches link authority or target
    /// state, disturbs failure suppression, or writes a transcript row.
    ///
    /// Every accepted command re-drives the current authoritative snapshot through the ordinary
    /// pipeline exactly once. That is a reevaluation promise and nothing more: normal
    /// authority/readiness/suppression gates stay in charge, and already receipted or net-reverted
    /// content produces no turn at all.
    func agentSessionLinkMutateAutoWakeSnooze(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference,
        command: AgentSessionLinkAutoWakeSnoozeCommand,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin
    ) -> Result<AgentSessionLinkAutoWakeSnoozeMutationOutcome, AgentSessionLinkAutoWakeSnoozeFailure> {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint) else {
            return .failure(.observerUnavailable)
        }
        let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint)
        let lane = snapshot?.autoWakeLanes.first { $0.reference == expectedReference }
        if let lane, lane.targetSessionID != targetSessionID {
            return .failure(.staleReference)
        }
        if case .set = command {
            // Set/extend is only meaningful for a lane that could otherwise admit a turn, so it
            // requires a current snapshot carrying the lane and a live effective selection. Clear
            // deliberately requires neither: a lane deselected or master-disabled after being snoozed
            // must still be releasable.
            guard let snapshot, let lane else { return .failure(.staleReference) }
            let selectedLanes = agentSessionLinkLiveSelectedAutoWakeLanes(snapshot, session: session)
            guard selectedLanes[lane.reference] != nil else {
                return .failure(.laneNotEffectivelySelected)
            }
        }

        let clock = session.oversight.snoozeClock
        let now = clock.now()
        var records = AgentSessionLinkAutoWakeSnooze.retainedRecords(
            session.oversight.autoWakeSnoozes,
            observerEndpoint: endpoint,
            currentReferences: snapshot.map { Set($0.autoWakeLanes.map(\.reference)) },
            now: now
        )
        let key = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: endpoint,
            reference: expectedReference
        )
        let existing = records[key]
        let change: AgentSessionLinkAutoWakeSnoozeChange
        switch command {
        case let .set(durationSeconds):
            // The cap is a per-operation *remaining horizon*, never a lifetime cap: the deadline only
            // ever moves forward, so repeated operations may extend indefinitely while no single one
            // of them leaves more than 24 hours on the clock.
            let candidate = now.advanced(
                by: .seconds(AgentSessionLinkAutoWakeSnooze.clampedDurationSeconds(durationSeconds))
            )
            if let existing {
                if candidate > existing.deadline {
                    // Only an operation that moves the deadline later takes over the origin.
                    records[key] = AgentSessionLinkAutoWakeSnoozeRecord(
                        key: key,
                        deadline: candidate,
                        origin: origin
                    )
                    change = .extended
                } else {
                    change = .alreadySnoozed
                }
            } else {
                records[key] = AgentSessionLinkAutoWakeSnoozeRecord(
                    key: key,
                    deadline: candidate,
                    origin: origin
                )
                change = .snoozed
            }
        case .clear:
            if existing == nil {
                change = .alreadyClear
            } else {
                records.removeValue(forKey: key)
                change = .cleared
            }
        }

        // Truthful about the one thing a mutation cannot undo. Past this boundary the provider call
        // may already be running: a set applies only to later admission, and a clear cannot retract it.
        let currentDispatchAlreadyStarted = session.oversight.pendingAutoWake.map {
            $0.observerEndpoint == endpoint && $0.phase == .dispatching
        } ?? false

        agentSessionLinkCommitAutoWakeSnoozes(records, endpoint: endpoint, session: session)
        agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(endpoint: endpoint, session: session)
        let projection = AgentSessionLinkAutoWakeSnoozeProjection.make(
            record: records[key],
            now: now,
            wallNow: clock.wallNow()
        )
        // Exactly one normal-pipeline reevaluation of the retained authoritative snapshot, for every
        // accepted command including `.alreadySnoozed` and `.alreadyClear`. No snapshot is fabricated:
        // with none published, the next authoritative publication performs the same evaluation.
        if let snapshot {
            agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
        }
        return .success(AgentSessionLinkAutoWakeSnoozeMutationOutcome(
            change: change,
            projection: projection,
            currentDispatchAlreadyStarted: currentDispatchAlreadyStarted
        ))
    }

    /// Drops snooze state whose exact observer incarnation is no longer live.
    ///
    /// Retirement, never transfer: an unlink, rebind, replacement, or teardown must leave the
    /// successor unsnoozed, and it must invalidate the task token so a resumed deadline callback
    /// cannot expire records the replacement never created.
    func agentSessionLinkPruneAutoWakeSnoozeState() {
        for (tabID, session) in sessions {
            guard !session.oversight.autoWakeSnoozes.isEmpty
                || session.oversight.snoozeTaskToken != nil
                || session.oversight.lastOversightWakeDispatch != nil
            else { continue }
            guard let endpoint = agentSessionLinkObserverEndpoint(tabID: tabID) else {
                session.oversight.retireSnoozeState()
                continue
            }
            // The wake stamp is endpoint-qualified, so a predecessor's timing already imposes no
            // delay; dropping it here keeps the state from outliving the incarnation that earned it.
            if let stamp = session.oversight.lastOversightWakeDispatch,
               stamp.observerEndpoint != endpoint
            {
                session.oversight.lastOversightWakeDispatch = nil
            }
            let retained = session.oversight.autoWakeSnoozes
                .filter { $0.key.observerEndpoint == endpoint }
            agentSessionLinkCommitAutoWakeSnoozes(retained, endpoint: endpoint, session: session)
            agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(endpoint: endpoint, session: session)
        }
    }

    /// The one mutating cleanup boundary: remove due and stale records, re-arm, repaint if changed.
    ///
    /// It never invokes the wake pipeline. Every caller owns its own single reevaluation, which is
    /// what keeps "expiry causes exactly one evaluation" true even when cleanup runs twice.
    func agentSessionLinkReconcileAutoWakeSnoozes(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession,
        currentReferences: Set<DomainAgentSessionLinkReference>?
    ) {
        // Deliberately broader than "are there snoozes?": the same task now also carries the routine
        // interval deadline, so an observer with no snooze records at all may still owe an arming.
        guard !session.oversight.autoWakeSnoozes.isEmpty
            || session.oversight.snoozeTaskToken != nil
            || session.oversight.lastOversightWakeDispatch != nil
        else { return }
        let cleaned = AgentSessionLinkAutoWakeSnooze.retainedRecords(
            session.oversight.autoWakeSnoozes,
            observerEndpoint: endpoint,
            currentReferences: currentReferences,
            now: session.oversight.snoozeClock.now()
        )
        agentSessionLinkCommitAutoWakeSnoozes(cleaned, endpoint: endpoint, session: session)
        agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(endpoint: endpoint, session: session)
    }

    /// Publishes one map change through the existing monitor seams, or nothing at all.
    ///
    /// The single commit boundary for every snooze change — set, extend, clear, deadline expiry, and
    /// membership pruning all land here — which is exactly why the authoritative repaint belongs
    /// here and nowhere else. `requestUIRefresh` only re-renders the *cached* monitor props, and the
    /// snooze a row displays is overlaid when those props are published, so expiry without the
    /// projection refresh below would correctly release the lane while the row went on claiming it
    /// was snoozed until some unrelated target event happened along.
    @discardableResult
    private func agentSessionLinkCommitAutoWakeSnoozes(
        _ records: [AgentSessionLinkAutoWakeSnoozeKey: AgentSessionLinkAutoWakeSnoozeRecord],
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession
    ) -> Bool {
        guard session.oversight.autoWakeSnoozes != records else { return false }
        // The setter feeds `noteMonitorObservationInputsChanged`; the repaint is this side's job.
        session.oversight.autoWakeSnoozes = records
        AgentSessionLinkRuntimeBridge.shared.requestObserverLocalPolicyRepaint(for: endpoint)
        requestUIRefresh(tabID: endpoint.tabID)
        return true
    }

    /// Maintains exactly one nearest-deadline task per observer session, for both policy deadlines.
    ///
    /// Snooze and interval expiry owe the same thing — one ordinary reevaluation of the retained
    /// snapshot — so they share one task, the earlier deadline wins, and simultaneous deadlines
    /// produce one evaluation.
    func agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        session: TabSession
    ) {
        let clock = session.oversight.snoozeClock
        let now = clock.now()
        let nextDeadline = session.oversight.nextAutoWakeDeadline(
            observerEndpoint: endpoint,
            now: now,
            includeRoutineInterval: agentSessionLinkRoutineIntervalDeferral(
                endpoint: endpoint,
                session: session
            ) != nil
        )
        session.oversight.snoozeDeadlineTask?.cancel()
        session.oversight.snoozeDeadlineTask = nil
        session.oversight.snoozeTaskToken = nil
        guard let nextDeadline else { return }
        let token = UUID()
        session.oversight.snoozeTaskToken = token
        session.oversight.snoozeDeadlineTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleepUntil(nextDeadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.agentSessionLinkHandleAutoWakeSnoozeDeadline(
                endpoint: endpoint,
                token: token,
                deadline: nextDeadline
            )
        }
    }

    /// Fails closed on every axis before mutating anything.
    ///
    /// The token proves both that this task is the current arming *and* that the same session object
    /// still owns the state, because a replacement incarnation never inherits a token. A stale or
    /// superseded callback performs no cleanup and no reevaluation.
    private func agentSessionLinkHandleAutoWakeSnoozeDeadline(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        token: UUID,
        deadline: ContinuousClock.Instant
    ) {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
              session.oversight.snoozeTaskToken == token
        else { return }
        guard session.oversight.snoozeClock.now() >= deadline else {
            // Resumed early. Nothing is due, so re-arm rather than expire anything.
            agentSessionLinkRearmAutoWakeSnoozeDeadlineTask(endpoint: endpoint, session: session)
            return
        }
        session.oversight.snoozeDeadlineTask = nil
        session.oversight.snoozeTaskToken = nil
        guard let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint) else {
            // No authoritative snapshot to reevaluate. Do the bookkeeping and stop: fabricating a
            // snapshot or a status edge here would invent content the queue never held.
            agentSessionLinkReconcileAutoWakeSnoozes(
                endpoint: endpoint,
                session: session,
                currentReferences: nil
            )
            return
        }
        // One explicit reevaluation of the retained authoritative snapshot, through the ordinary
        // publication entry point — which is also where the due records are removed and the next
        // deadline is armed.
        agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
    }

    func agentSessionLinkCurrentPassiveSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        guard let snapshot = agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID],
              snapshot.observerEndpoint == endpoint
        else { return nil }
        return snapshot
    }

    /// Prospective admission, not a delivery promise. The poll itself normally owns the active
    /// turn. Reuse live policy once per batch, without requiring an already pending status edge.
    func statusWakeLanes(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, queueEpoch: UUID, queueRevision: UInt64
    ) -> [DomainAgentSessionLinkReference: DomainAgentSessionLinkEndpointIdentity] {
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
              !session.hasLinkedWakeDraft, session.oversight.suppressedWakeFingerprint == nil,
              !session.oversight.pendingAutoWakeOwnsTransportBoundary,
              let context = agentSessionLinkPromptContext(for: session), context.epoch.allowsSupplement,
              let snapshot = agentSessionLinkCurrentPassiveSnapshot(for: endpoint), snapshot.isEnabled, snapshot.isDeliverable,
              snapshot.queueEpoch == queueEpoch, snapshot.queueRevision == queueRevision,
              context.inventory.linkSetRevision == snapshot.linkSetRevision else { return [:] }
        if let refusal = agentSessionLinkAutoWakeRouteRefusal(session), refusal != .runStateIsActive { return [:] }
        let lanes = agentSessionLinkAutoWakeAdmission(snapshot, session: session, endpoint: endpoint).routineAdmittingLanes
        var result: [DomainAgentSessionLinkReference: DomainAgentSessionLinkEndpointIdentity] = [:]
        for item in context.inventory.items {
            guard let reference = item.reference, let lane = lanes[reference],
                  lane.targetEndpoint.sessionID == item.targetSessionID else { continue }
            result[reference] = lane.targetEndpoint
        }
        return result
    }

    // MARK: Gates

    func agentSessionLinkAutoWakeSession(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> TabSession? {
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = sessions[endpoint.tabID]
        else {
            return nil
        }
        return session
    }

    /// The two routes a wake may take, or `nil` while the observer is not dispatchable at all.
    enum AutoWakeRoute: Equatable {
        /// Fully idle: start one typed system-origin follow-up run.
        case idleFollowUp
        /// Waiting for its own user's next instruction: resume that one-shot continuation instead of
        /// starting a second run alongside it.
        case waitingContinuation
    }

    /// ACP's prompt return is terminal, not an initial-send receipt. Its own ordinary instruction
    /// wait therefore yields execution ownership before that return; optional receipts stay with the
    /// captured transport callback. Never release a preparation/cancellation fence or a foreign run.
    func agentSessionLinkReleasePeriodicACPContinuationSlot(for session: TabSession) {
        guard let attempt = session.oversight.pendingAutoWake,
              attempt.isPeriodic, attempt.phase == .dispatching,
              attempt.physicalOutcome == .ambiguous,
              session.selectedAgent.acpProviderID != nil,
              let runAttemptID = session.activeRunAttemptID,
              attempt.periodicProducerDispatchID == .acpPromptTurn(runAttemptID: runAttemptID),
              sessions[session.tabID] === session,
              agentSessionLinkObserverEndpoint(tabID: session.tabID) == attempt.observerEndpoint,
              !session.hasPendingCodexHookReviewWait, !session.hasActiveCodexHookGateOperation,
              agentSessionLinkAutoWakeRoute(session) == .waitingContinuation else { return }
        // This is the reservation coordinator, not the producer. Do not cancel periodicProducerTask.
        attempt.task?.cancel()
        session.oversight.pendingAutoWake = nil
        session.noteMonitorObservationInputsChanged()
        agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session)
    }

    /// Which route, if any, this observer can take right now.
    ///
    /// Deliberately one function for both, so "is it safe to wake?" and "how would we wake?" cannot
    /// drift. A pending approval, question, input request, permission prompt, or review is never a
    /// route: answering one is a different capability than delivering an update, and lane data is
    /// never an interaction response.
    func agentSessionLinkAutoWakeRoute(
        _ session: TabSession,
        refusalPhase: AgentSessionLinkAutoWakeAttempt.Phase? = nil
    ) -> AutoWakeRoute? {
        if let predicate = agentSessionLinkAutoWakeRouteRefusal(session) {
            if let refusalPhase {
                // Closed predicate vocabulary and the existing phase only: no endpoint or content.
                AgentSessionLinkAutoWakeDiagnostics.routeRefused(predicate: predicate, phase: refusalPhase)
            }
            return nil
        }
        // `waitingPrompt`/`instructionContinuation` is ordinary "what next?" state, which the shared
        // blocker set above has already proven carries no interaction of its own.
        if session.instructionContinuation != nil, session.runState == .waitingForUser {
            return .waitingContinuation
        }
        return .idleFollowUp
    }

    /// Every blocker an inbound `send` has to clear, minus the two that describe the wake itself.
    ///
    /// Reused rather than restated so a blocker can never be enforced for one caller and forgotten
    /// for the other. `pendingOversightAutoWake` is excluded because *this* attempt is it, and the
    /// waiting-prompt pair is excluded because it is a route rather than a blocker.
    private typealias AutoWakeRouteRefusal = AgentSessionLinkAutoWakeDiagnostics.GatePredicate

    /// First refusing predicate, shared by routing and its bounded release-safe diagnostic.
    private func agentSessionLinkAutoWakeRouteRefusal(_ session: TabSession) -> AutoWakeRouteRefusal? {
        guard !session.claudeContextBlocksAutoWake else { return .claudeSizeFailure }
        guard !session.bindingTransitionInProgress else { return .bindingTransitionInProgress }
        guard session.permitsBoundOperationAndSave else { return .hasLoadedPersistedState }
        guard !session.terminalCommitInProgress else { return .terminalCommitInProgress }
        guard !session.mcpFollowUpRunPending else { return .mcpFollowUpRunPending }
        guard !agentSelfCompactBlocksNotificationWake(session) else { return .selfCompactBlocksNotificationWake }
        guard !session.isComposerSubmissionInFlight else { return .isComposerSubmissionInFlight }
        guard !session.isPreparingInitialWorktree else { return .isPreparingInitialWorktree }
        guard !session.isChangingExecutionLocation else { return .isChangingExecutionLocation }
        guard session.pendingInstructions.isEmpty, !session.hasPendingDirectSends else { return .pendingInstructions }
        guard session.pendingACPSteeringInstructions.isEmpty else { return .pendingACPSteeringInstructions }
        guard session.pendingClaudeSteeringInstructions.isEmpty else { return .pendingClaudeSteeringInstructions }
        guard !session.isSettlingACPBackgroundCompaction else { return .isSettlingACPBackgroundCompaction }
        guard session.pendingAskUser == nil else { return .pendingAskUser }
        guard session.pendingUserInputRequest == nil else { return .pendingUserInputRequest }
        guard session.pendingApproval == nil else { return .pendingApproval }
        guard session.pendingPermissionsRequest == nil else { return .pendingPermissionsRequest }
        guard session.pendingMCPElicitationRequest == nil else { return .pendingMCPElicitationRequest }
        guard session.pendingApplyEditsReview == nil else { return .pendingApplyEditsReview }
        guard session.pendingWorktreeMergeReview == nil else { return .pendingWorktreeMergeReview }
        if session.instructionContinuation != nil, session.runState == .waitingForUser { return nil }
        guard !session.runState.isActive else { return .runStateIsActive }
        guard session.runState != .waitingForUser else { return .waitingForUserWithoutContinuation }
        return nil
    }

    /// All exact lanes carried by this authoritative queue publication, regardless of routine
    /// Auto-wake selection.
    func agentSessionLinkAutoWakeLanesByReference(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot
    ) -> [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane] {
        // Last wins rather than trapping if a malformed publication duplicates a reference. Every
        // attention occurrence still has to match the surviving lane's exact target identity.
        snapshot.autoWakeLanes.reduce(into: [:]) { lanes, lane in
            lanes[lane.reference] = lane
        }
    }

    /// The lanes this observer has selected for routine status/overflow Auto-wake **right now**.
    ///
    /// The snapshot supplies the lanes; the selection comes from the session, never from the lane's
    /// own `isEffectivelySelected`. That flag is a projection frozen when the lane was last
    /// published, and a toggle the user just flipped reaches it only on the next authoritative
    /// refresh. Scheduling and the acceptance fence both run on the same main actor as the selection
    /// write, so reading the setting directly is what linearizes them: routine status from a
    /// deselected lane cannot cross the transport boundary on the strength of a stale republication,
    /// and a freshly selected one is not left waiting for one.
    func agentSessionLinkLiveSelectedAutoWakeLanes(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        session: TabSession
    ) -> [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane] {
        let oversight = session.oversight
        return snapshot.autoWakeLanes.reduce(into: [:]) { lanes, lane in
            guard oversight.isLaneEffectivelySelected(targetSessionID: lane.targetSessionID) else { return }
            lanes[lane.reference] = lane
        }
    }

    /// Whether the queue's unattributed overflow may reserve a wake on its own.
    ///
    /// `unacknowledgedOverflowCount` is a whole-queue count: it records that status edges were
    /// dropped, never which lane produced them. Treating "some lane is selected" as sufficient
    /// therefore lets an unselected target's dropped edges start an autonomous turn about a session
    /// the user deliberately excluded — the one thing per-target selection exists to prevent.
    ///
    /// The conservative rule, deliberately chosen over attributing overflow per link: overflow counts
    /// only when *every* live lane is selected, so the dropped edges provably cannot have come from
    /// an excluded one. Master-on satisfies it by construction, so the whole-observer case is
    /// unchanged. The cost is a missed wake for pure overflow while any lane is unselected, and the
    /// content stays owed to the next natural turn either way.
    ///
    /// One predicate for both scheduling and the acceptance fence: an attempt that could be reserved
    /// under a rule the fence does not share would be scheduled and then silently refused, or worse,
    /// accepted on a broader rule than the one that admitted it.
    func agentSessionLinkAllLiveLanesAdmitUnattributedOverflow(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        selectedLanes: [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane],
        snoozedReferences: Set<DomainAgentSessionLinkReference>
    ) -> Bool {
        guard !snapshot.autoWakeLanes.isEmpty else {
            return false
        }
        // An active snooze on *any* live lane blocks pure overflow for exactly the reason an
        // unselected lane does: the dropped edges are unattributed, so they may have come from the
        // lane the user just silenced. The content stays owed to a natural turn either way.
        return snapshot.autoWakeLanes.allSatisfy {
            selectedLanes[$0.reference] != nil && !snoozedReferences.contains($0.reference)
        }
    }

    private func agentSessionLinkOverflowAloneMayWake(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        selectedLanes: [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane],
        snoozedReferences: Set<DomainAgentSessionLinkReference>
    ) -> Bool {
        guard snapshot.unacknowledgedOverflowCount > 0 else {
            return false
        }
        return agentSessionLinkAllLiveLanesAdmitUnattributedOverflow(
            snapshot,
            selectedLanes: selectedLanes,
            snoozedReferences: snoozedReferences
        )
    }

    // MARK: Admission

    /// Everything one publication says about whether a wake may be admitted.
    ///
    /// One value rather than five recomputations: reservation, absorption, selection fencing, snooze
    /// mutation, deadline expiry, readiness settlement, and the physical-acquisition fence all read
    /// this, so an attempt can never be admitted under a rule the fence does not share.
    struct AgentSessionLinkAutoWakeAdmission {
        /// The lanes that would admit routine status under selection and snooze alone — or, for a
        /// manual attempt, every exact live lane. Every other live lane is a hitchhiker: its rows
        /// still render in an admitted claim, but they are never the reason a turn starts.
        ///
        /// Deliberately *pre-interval*, because the timer and the countdown need the counterfactual.
        let routineLanesBeforeInterval:
            [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane]
        /// At least one pending entry belongs to a pre-interval routine-admitting lane.
        let hasConcreteEntryBeforeInterval: Bool
        let overflowAloneMayWakeBeforeInterval: Bool
        /// Purposeful attention belongs to an exact live lane and deliberately ignores routine
        /// Auto-wake selection, that lane's snooze, and the routine interval. The request remains
        /// generation-qualified; it does not broaden status or overflow admission for that lane.
        let admittingAttentionOccurrences:
            [AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity]
        let admittingOverseerMessageOccurrences:
            [AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity]
        /// The strictly-future routine-interval deadline currently deferring routine admission, or
        /// `nil` when limiting is off, elapsed, stamped by another incarnation, or bypassed.
        let routineDeferredUntil: ContinuousClock.Instant?
        /// Whether this calculation was made for the user's own `Wake now`.
        let isManual: Bool

        /// The lanes that may admit routine status *right now*.
        ///
        /// Emptied rather than merely reported while the interval defers: `routineLaneAdmits` is what
        /// the physical fence uses to tell a basis from a hitchhiker, so a boolean-only gate would
        /// still let a deferred rendered row justify a provider call.
        var routineAdmittingLanes:
            [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane]
        {
            routineDeferredUntil == nil ? routineLanesBeforeInterval : [:]
        }

        var hasConcreteAdmittingEntry: Bool {
            routineDeferredUntil == nil && hasConcreteEntryBeforeInterval
        }

        var overflowAloneMayWake: Bool {
            routineDeferredUntil == nil && overflowAloneMayWakeBeforeInterval
        }

        var hasAdmissionBasis: Bool {
            hasConcreteAdmittingEntry
                || overflowAloneMayWake
                || !admittingAttentionOccurrences.isEmpty
                || !admittingOverseerMessageOccurrences.isEmpty
        }

        /// Whether a status row from this lane counts as a routine basis rather than a hitchhiker.
        func routineLaneAdmits(_ reference: DomainAgentSessionLinkReference) -> Bool {
            routineAdmittingLanes[reference] != nil
        }

        /// The interval deadline that currently owes exactly one reevaluation, or `nil`.
        ///
        /// One truth behind both the armed deadline and the countdown: routine content would admit
        /// but for the interval, is not the shape already parked in suppression, and the provider
        /// context could carry it. Anything else would arm a timer for a wake that cannot happen.
        func routineDeferralOwingReevaluation(
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
            promptEligible: () -> Bool
        ) -> ContinuousClock.Instant? {
            guard let routineDeferredUntil,
                  hasConcreteEntryBeforeInterval || overflowAloneMayWakeBeforeInterval
            else {
                return nil
            }
            if let suppressed,
               !addsAdmissionContent(fingerprint, after: suppressed)
            {
                return nil
            }
            guard promptEligible() else { return nil }
            return routineDeferredUntil
        }

        /// The full fresh-reservation verdict, in the fixed order the pipeline asks its questions.
        ///
        /// `promptEligible` is a closure so the provider-context read happens only once the cheaper
        /// basis and suppression gates have passed, exactly as the inline guards it replaced did.
        func decision(
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
            promptEligible: () -> Bool
        ) -> AgentSessionLinkWakeAdmissionDecision {
            guard hasAdmissionBasis else {
                // Truthful only when the interval is the *sole* remaining delay; a suppressed or
                // prompt-ineligible queue keeps reporting the gate that would have refused it anyway.
                if routineDeferralOwingReevaluation(
                    fingerprint: fingerprint,
                    suppressed: suppressed,
                    promptEligible: promptEligible
                ) != nil {
                    return .suppress(.routineIntervalDeferred)
                }
                return .suppress(.noAdmissionBasis)
            }
            guard hasUnsuppressedAdmissionBasis(fingerprint: fingerprint, suppressed: suppressed) else {
                return .suppress(.failureSuppressed)
            }
            guard promptEligible() else { return .suppress(.promptIneligible) }
            // The user asked for this one explicitly, so it is neither a routine nor an attention
            // basis and must not be re-derived from queue state that deliberately did not admit it.
            if isManual { return .admit(.manual) }
            if let occurrence = requiredOverseerMessageOccurrence(
                fingerprint: fingerprint,
                suppressed: suppressed
            ) {
                return .admit(.purposefulOverseerMessage(occurrence))
            }
            if let occurrence = requiredAttentionOccurrence(
                fingerprint: fingerprint,
                suppressed: suppressed
            ) {
                return .admit(.purposefulAttention(occurrence))
            }
            return .admit(.routineStatusOrOverflow)
        }

        private var hasOrdinaryAdmissionBasis: Bool {
            hasConcreteAdmittingEntry || overflowAloneMayWake
        }

        /// A receipt can shrink the queue without producing a new wake reason. Compare the
        /// current occurrences against the failure, so settling edges cannot re-arm survivors.
        private func addsRoutineContent(
            _ fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            after suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint
        ) -> Bool {
            if fingerprint.queueEpoch != suppressed.queueEpoch || fingerprint.overflowProduced > suppressed.overflowProduced {
                return true
            }
            guard !fingerprint.edges.isEmpty, fingerprint.edges != suppressed.edges else { return false }
            let previousEdges = Set(suppressed.edges)
            return fingerprint.edges.contains { !previousEdges.contains($0) }
        }

        private func addsAdmissionContent(
            _ fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            after suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint
        ) -> Bool {
            addsRoutineContent(fingerprint, after: suppressed)
                || !unsuppressedAdmittingAttentionOccurrences(suppressed: suppressed).isEmpty
                || !admittingOverseerMessageOccurrences.isEmpty
        }

        func unsuppressedAdmittingAttentionOccurrences(
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
        ) -> [AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity] {
            guard !isManual, let suppressed else { return admittingAttentionOccurrences }
            let suppressedOccurrences = Set(suppressed.attentionOccurrences)
            return admittingAttentionOccurrences.filter {
                !suppressedOccurrences.contains($0)
            }
        }

        func ordinaryAdmissionBasisIsSuppressed(
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
        ) -> Bool {
            guard hasOrdinaryAdmissionBasis, let suppressed else { return false }
            return !addsRoutineContent(fingerprint, after: suppressed)
        }

        /// Whether the publication has a basis that is not the exact structural failure already
        /// parked in suppression.
        ///
        /// An attention occurrence without matching exact live lane membership is deliberately absent
        /// from `admittingAttentionOccurrences`, so stale authority cannot re-arm an otherwise
        /// suppressed status shape merely by changing the queue's full fingerprint.
        ///
        /// A manual attempt ignores suppression for itself alone, and neither clears nor rewrites the
        /// stored fingerprint, so a later automatic publication of the same shape stays suppressed.
        func hasUnsuppressedAdmissionBasis(
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
        ) -> Bool {
            guard hasAdmissionBasis else { return false }
            if isManual { return true }
            guard let suppressed else { return true }
            return addsAdmissionContent(fingerprint, after: suppressed)
        }

        func requiredOverseerMessageOccurrence(
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
        ) -> AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? {
            guard !hasOrdinaryAdmissionBasis || ordinaryAdmissionBasisIsSuppressed(
                fingerprint: fingerprint,
                suppressed: suppressed
            ) else { return nil }
            return admittingOverseerMessageOccurrences.first
        }

        /// Attention is required when no ordinary basis admits, or when attention is the only thing
        /// that makes an otherwise failure-suppressed ordinary shape new.
        func requiredAttentionOccurrence(
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
            suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
        ) ->
            AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity?
        {
            guard let first = admittingAttentionOccurrences.first else { return nil }
            let newlyAdmitting = unsuppressedAdmittingAttentionOccurrences(
                suppressed: suppressed
            )
            if !hasOrdinaryAdmissionBasis {
                if let newlyAdmitting = newlyAdmitting.first {
                    return newlyAdmitting
                }
                guard let suppressed else { return first }
                // A newly produced status or overflow may still re-arm this occurrence. A receipt
                // settling existing content cannot replace the attempt's required successor.
                guard addsRoutineContent(fingerprint, after: suppressed) else { return nil }
                return first
            }
            guard ordinaryAdmissionBasisIsSuppressed(
                fingerprint: fingerprint,
                suppressed: suppressed
            ) else { return nil }
            return newlyAdmitting.first
        }
    }

    /// Resolves the admission calculation against live session state and the monotonic clock.
    ///
    /// Elapsed records are treated as inactive here, before any cleanup runs, so a delayed deadline
    /// task — snooze or interval — can never keep a lane suppressed past its own deadline.
    ///
    /// `basis` is the reservation this evaluation belongs to, or `nil` for ordinary policy. Only
    /// `.manual` changes it, and only three inputs: every exact live lane admits, snoozes do not
    /// filter, and the interval does not defer. None of the three is written.
    func agentSessionLinkAutoWakeAdmission(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        session: TabSession,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        basis: AgentSessionLinkWakeAdmissionDecision.Basis? = nil,
        acquiredAttempt: AgentSessionLinkAutoWakeAttempt? = nil
    ) -> AgentSessionLinkAutoWakeAdmission {
        let isManual = basis == .manual
        // A retry of a physically acquired input is the same wake. Its grant,
        // selection and snooze still have to qualify below.
        if !isManual, acquiredAttempt?.phase != .dispatching, GlobalSettingsStore.shared.automaticWakesPaused() {
            return AgentSessionLinkAutoWakeAdmission(
                routineLanesBeforeInterval: [:], hasConcreteEntryBeforeInterval: false,
                overflowAloneMayWakeBeforeInterval: false, admittingAttentionOccurrences: [],
                admittingOverseerMessageOccurrences: [], routineDeferredUntil: nil, isManual: false
            )
        }
        let lanesByReference = agentSessionLinkAutoWakeLanesByReference(snapshot)
        let selectedLanes = isManual
            ? lanesByReference
            : agentSessionLinkLiveSelectedAutoWakeLanes(snapshot, session: session)
        let snoozedReferences = isManual
            ? []
            : session.oversight.activeSnoozedReferences(observerEndpoint: endpoint)
        let routineLanes = selectedLanes.filter { !snoozedReferences.contains($0.key) }
        let now = session.oversight.snoozeClock.now()
        let routineDeadline: ContinuousClock.Instant? = if let acquired = acquiredAttempt?.acquiredInterval, acquired.stamp.observerEndpoint == endpoint,
                                                           acquired.stamp == session.oversight.lastOversightWakeDispatch
        {
            // An acquisition cannot block its own retry. A message admitted
            // during an earlier deferral cannot lend that exemption to status.
            session.oversight.routineWakeIntervalEnabled
                ? acquired.priorDeadline.flatMap { $0 > now ? $0 : nil } : nil
        } else {
            session.oversight.routineWakeIntervalDeferral(observerEndpoint: endpoint, now: now)
        }
        let admittingOverseerMessages: [AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity] =
            session.isExcludedFromOverseerMessages
                ? []
                : snapshot.overseerMessages.compactMap { message in
                    guard isManual || !session.oversight.suppressedOverseerMessageOccurrences.contains(message.occurrence),
                          agentSessionLinkOverseerMessageMatchesExactCurrentLane(
                              message,
                              snapshot: snapshot,
                              lanesByReference: lanesByReference
                          )
                    else {
                        return nil
                    }
                    return message.occurrence
                }
        return AgentSessionLinkAutoWakeAdmission(
            routineLanesBeforeInterval: routineLanes,
            hasConcreteEntryBeforeInterval: snapshot.entries.contains {
                routineLanes[$0.reference] != nil && (isManual || $0.isRoutineWakeEligible)
            },
            overflowAloneMayWakeBeforeInterval: agentSessionLinkOverflowAloneMayWake(
                snapshot,
                selectedLanes: selectedLanes,
                snoozedReferences: snoozedReferences
            ),
            admittingAttentionOccurrences: snapshot.attentionRequests.compactMap { request in
                guard agentSessionLinkAttentionRequestMatchesExactCurrentLane(
                    request,
                    snapshot: snapshot,
                    lanesByReference: lanesByReference
                ) else {
                    return nil
                }
                return request.occurrence
            },
            admittingOverseerMessageOccurrences: admittingOverseerMessages,
            routineDeferredUntil: isManual ? nil : routineDeadline,
            isManual: isManual
        )
    }

    /// Resolves the fresh-reservation verdict for one publication, reading the provider context only
    /// if the basis and suppression gates pass.
    func agentSessionLinkWakeAdmissionDecision(
        _ admission: AgentSessionLinkAutoWakeAdmission,
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        session: TabSession
    ) -> AgentSessionLinkWakeAdmissionDecision {
        admission.decision(
            fingerprint: fingerprint,
            suppressed: session.oversight.suppressedWakeFingerprint,
            promptEligible: { agentSessionLinkPromptContext(for: session)?.epoch.allowsSupplement == true }
        )
    }

    /// Linearizes one Auto-wake selection change with scheduling and the acceptance fence.
    ///
    /// Runs synchronously, in the same main-actor step as the setting write, so it retracts a routine
    /// attempt the change just made ineligible rather than leaving it alive until something else
    /// happens to re-evaluate it. An exact attention-backed attempt remains eligible by design.
    func agentSessionLinkFenceAutoWakeSelectionChange(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        // Also the interval fence: a limit switched on while a routine attempt is merely scheduled
        // retracts it here, in the same main-actor step as the write, rather than leaving it alive
        // until some unrelated publication happens along. Attention-backed and manual attempts are
        // evaluated under their own basis and survive by design.
        guard let session = agentSessionLinkAutoWakeSession(for: endpoint),
              let attempt = session.oversight.pendingAutoWake,
              attempt.phase != .cancelledBeforeDispatch,
              !agentSessionLinkAutoWakeAttemptIsStillEligible(attempt, session: session)
        else { return }
        cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
    }

    /// The shared final fence, evaluated identically at readiness settlement, selection changes, and
    /// the physical-acquisition boundary.
    ///
    /// It reads live selection and live snoozes for routine status/overflow. Exact purposeful
    /// attention deliberately bypasses those two policy controls but must still satisfy every exact
    /// occurrence, authority, claim, readiness, and transport gate represented here.
    func agentSessionLinkAutoWakeAttemptIsStillEligible(
        _ attempt: AgentSessionLinkAutoWakeAttempt,
        session: TabSession
    ) -> Bool {
        guard !session.claudeContextBlocksAutoWake else { return false }
        if attempt.isPeriodic {
            return agentSessionLinkPeriodicWakeIsEligible(session, endpoint: attempt.observerEndpoint)
        }
        guard sessions[attempt.observerEndpoint.tabID] === session,
              agentSessionLinkObserverEndpoint(tabID: attempt.observerEndpoint.tabID)
              == attempt.observerEndpoint,
              let snapshot = agentSessionLinkPassiveNoticesBySessionID[attempt.observerEndpoint.sessionID],
              snapshot.observerEndpoint == attempt.observerEndpoint,
              snapshot.queueEpoch == attempt.queueEpoch,
              snapshot.isDeliverable,
              snapshot.hasDeliverableContent
        else { return false }
        let admission = agentSessionLinkAutoWakeAdmission(
            snapshot,
            session: session,
            endpoint: attempt.observerEndpoint,
            basis: attempt.admissionBasis
        )
        return admission.hasAdmissionBasis
    }

    /// Whether an undispatchable observer is merely busy rather than gone.
    func agentSessionLinkAutoWakeMayStillSettle(_ session: TabSession) -> Bool {
        guard let attempt = session.oversight.pendingAutoWake else { return false }
        return agentSessionLinkAutoWakeAttemptIsStillEligible(attempt, session: session)
    }

    func agentSessionLinkLogAutoWakeGate(
        _ endpoint: DomainAgentSessionLinkEndpointIdentity,
        _ fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
        _ decision: String
    ) {
        #if DEBUG
            // Identity, structural shape, and decision only. Never a name, a preview, or any other
            // target-derived content.
            perfRecorder.event(
                "sessionLink.autoWake",
                tabID: endpoint.tabID,
                fields: [
                    "session": endpoint.sessionID.uuidString,
                    "edges": String(fingerprint?.edges.count ?? 0),
                    "attention": String(fingerprint?.attentionOccurrences.count ?? 0),
                    "overflow": String(fingerprint?.overflowProduced ?? 0),
                    "decision": decision
                ]
            )
        #else
            _ = (endpoint, fingerprint, decision)
        #endif
    }
}
