import AppKit
import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptSettingsCore

@MainActor
extension AgentSessionLinkRuntimeBridge {
    // MARK: - One pending send per link generation

    @MainActor
    final class PendingSendState {
        /// At most one pre-authorized send per **current link generation**.
        ///
        /// Deliberately a plain main-actor dictionary rather than a queue subsystem: there is no
        /// persistence, no history, no priority, no second message, and no timer. Every entry is keyed by
        /// the exact generation it was admitted under, so a revoked or re-added link starts empty rather
        /// than inheriting work the user granted under authority they have since removed.
        fileprivate var entries: [DomainAgentSessionLinkReference: AgentSessionLinkPendingSend] = [:]
        /// The single terminal outcome each link retains for its observer's `poll`.
        ///
        /// Overwritten by the next queue mutation and dropped with the link. It exists so a queued
        /// delivery that settled between two polls is still observable without a notification subsystem.
        fileprivate var results:
            [DomainAgentSessionLinkReference: AgentSessionLinkPendingSendResult] = [:]
    }

    func hasPendingSend(on reference: DomainAgentSessionLinkReference) -> Bool {
        pendingSendState.entries[reference] != nil
    }

    func discardPendingSendsForTermination() {
        guard isFrozenForTermination else { return }
        pendingSendState.entries.removeAll()
        pendingSendState.results.removeAll()
    }

    /// Admits one pre-authorized send for delivery when the target next becomes sendable.
    ///
    /// Admission carries no proof about the caller's own turn. The user's exact direct grant is the
    /// delegation, and the observer is responsible under the trusted prompt contract for queueing
    /// only in service of an explicit current or standing instruction from its own user. Everything
    /// structural — the link, both endpoint incarnations, the target's readiness — is proven again
    /// at every drain, because those facts genuinely can change.
    ///
    /// The order below is the contract. The slot is arbitrated before anything is resolved, so an
    /// idempotent retry never re-resolves a workflow; the ledger is consulted before the workflow is
    /// resolved, so an already-settled key replays even if the workflow it named is gone; and the
    /// slot is arbitrated a second time after those awaits, because both of them suspend.
    func queueSend(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String,
        workflowReference: AgentWorkflowReference?,
        replacePending: Bool
    ) async -> QueueOutcome {
        guard !isFrozenForTermination else { return .send(.rejected(.shuttingDown)) }
        guard let host else { return .send(.rejected(.denied)) }
        // Exact granted incarnation only: a stale or duplicate live incarnation of the same session
        // UUID must not install an entry against a lease it was never granted.
        guard await authorizedObserver(target: target, host: host) != nil else { return .send(.rejected(.denied)) }

        let reference = target.lease.reference
        let digest = AgentSessionLinkMessageDigest.digest(
            message: message,
            workflowSelector: AgentWorkflowReference.canonicalSelector(for: workflowReference)
        )

        // First arbitration: short-circuits everything that needs no lookup at all.
        enum SlotArbitration {
            case install(replaced: Bool)
            case settled(QueueOutcome)
        }
        @MainActor func arbitrateSlot() async -> SlotArbitration {
            switch AgentSessionLinkPendingSend.slotDecision(
                current: pendingSendState.entries[reference],
                idempotencyKey: idempotencyKey,
                requestDigest: digest,
                replacePending: replacePending
            ) {
            case let .replay(revision):
                await .settled(drainAndReport(
                    reference: reference,
                    revision: revision,
                    replaced: false,
                    duplicate: true
                ))
            case .conflict:
                .settled(.send(.rejected(.idempotencyConflict)))
            case .occupied:
                .settled(.result(.pendingSendExists))
            case .tooLate:
                .settled(.result(.tooLate))
            case let .install(replaced):
                .install(replaced: replaced)
            }
        }
        switch await arbitrateSlot() {
        case .install: break
        case let .settled(outcome): return outcome
        }

        // Consulted before the workflow is resolved: a key whose delivery already settled has to
        // replay its stored outcome even when the workflow it originally named has since been
        // renamed or deleted. This reserves nothing, so no in-flight slot is held while the message
        // waits for the target.
        switch await authority.probeSend(
            lease: target.lease,
            idempotencyKey: idempotencyKey,
            messageDigest: digest
        ) {
        case .unused:
            break
        case let .duplicate(receipt):
            return .send(.receipt(receipt))
        case .inProgress:
            return .send(.rejected(.sendAlreadyInProgress))
        case .indeterminate:
            return .send(.blocked(.persistenceIndeterminate))
        case .conflict:
            return .send(.rejected(.idempotencyConflict))
        case let .rejected(error):
            return .send(.rejected(error == .runtimeShuttingDown ? .shuttingDown : .denied))
        }

        // Resolved before the slot is touched. A reference nothing answers to therefore leaves any
        // existing entry exactly as it was, which is the whole point of validating the replacement
        // in full before installing it.
        var workflow: AgentWorkflowDefinition?
        if let workflowReference {
            guard let resolved = workflowReference.resolved() else {
                return .send(.workflowUnavailable(reference: workflowReference.reference))
            }
            workflow = resolved
        }

        // Second arbitration. The probe suspended, so the entry this call decided to displace may
        // have drained, been cancelled, or been replaced meanwhile.
        let replaced: Bool
        switch await arbitrateSlot() {
        case let .install(wasReplaced): replaced = wasReplaced
        case let .settled(outcome): return outcome
        }

        // Atomic on the main actor: the old entry stops existing and the new one starts in the same
        // synchronous step, so no drain can ever observe a slot that is momentarily empty or doubly
        // occupied. A drain already suspended on the old revision compares out at its next fence.
        guard let startStopFence = host.agentSessionLinkStartStopFence(for: target.candidate) else {
            return .send(.blocked(.endpointStopFence))
        }
        if let workflow, !host.agentSessionLinkAdmitsWorkflow(workflow, for: target.candidate) {
            return .send(.blocked(.workflowUnavailable))
        }
        let entry = AgentSessionLinkPendingSend(
            revision: UUID(),
            reference: reference,
            observerEndpoint: target.lease.observer,
            targetSessionID: target.lease.target.sessionID,
            targetEndpoint: target.lease.target,
            startStopFence: startStopFence,
            message: message,
            idempotencyKey: idempotencyKey,
            requestDigest: digest,
            workflow: workflow,
            queuedAt: now()
        )
        pendingSendState.entries[reference] = entry
        pendingSendState.results.removeValue(forKey: reference)
        return await drainAndReport(
            reference: reference,
            revision: entry.revision,
            replaced: replaced,
            duplicate: false
        )
    }

    /// Removes this link's pending entry, if the caller still identifies it and it has not crossed
    /// its commit cutoff.
    ///
    /// Four exact checks, and nothing at all about what started the caller's turn. The caller must
    /// present the exact granted observer incarnation — a drifted or duplicate one invalidates the
    /// endpoint instead of mutating a queue it does not hold the lease for. The entry must exist under
    /// this link's current reference, so a cancel aimed at a replaced generation removes nothing. Its
    /// `idempotency_key` must match the queued message, so a stale cancel cannot discard a newer
    /// replacement that took the slot. And the entry must still be in a cancellable phase: past the
    /// commit fence the send is no longer stoppable, and `too_late` is the only honest answer.
    func cancelPendingSend(
        target: AuthorizedTarget,
        idempotencyKey: String
    ) async -> QueueOutcome {
        guard let host else { return .send(.rejected(.denied)) }
        // Exact granted incarnation only, for the same reason admission requires it: a drifted or
        // duplicate incarnation must not mutate a queue it does not hold the lease for.
        guard await authorizedObserver(target: target, host: host) != nil else { return .send(.rejected(.denied)) }
        let reference = target.lease.reference
        guard let entry = pendingSendState.entries[reference] else { return .result(.notPending) }
        // Matched on both the current link reference and the key, so a stale cancel issued against an
        // entry that has since been replaced removes nothing.
        guard entry.idempotencyKey == idempotencyKey else { return .result(.pendingSendMismatch) }
        guard entry.phase.isCancellable else { return .result(.tooLate) }
        pendingSendState.entries.removeValue(forKey: reference)
        // A cancellation is a queue mutation like any other, so the outcome the slot was retaining
        // stops being current with it.
        pendingSendState.results.removeValue(forKey: reference)
        return .result(.cancelled)
    }

    /// A committed inbound drain cannot be withdrawn and must win before Stop admission.
    func hasCommittedInboundPendingSend(to targetEndpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        pendingSendState.entries.values.contains {
            $0.addresses(targetEndpoint) && !$0.phase.isCancellable
        }
    }

    /// Synchronous post-fence arbitration for one exact target incarnation.
    /// A committed drain is past the withdrawal cutoff, so the caller must refuse Stop instead.
    @discardableResult
    func withdrawCancellableInboundPendingSends(
        to targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        requiringNoCommittedDrain: Bool = true
    ) -> Bool {
        let matching = pendingSendState.entries.filter { $0.value.addresses(targetEndpoint) }
        if requiringNoCommittedDrain, matching.values.contains(where: { !$0.phase.isCancellable }) {
            return false
        }
        for (reference, entry) in matching where entry.phase.isCancellable {
            clearPendingSend(
                reference: reference,
                revision: entry.revision,
                idempotencyKey: entry.idempotencyKey,
                retaining: .failed(.targetStopped)
            )
        }
        return true
    }

    /// This link's observer-facing queue state.
    func pendingSendProjection(
        for lease: DomainAgentSessionLinkLease
    ) -> AgentSessionLinkPendingSendProjection {
        AgentSessionLinkPendingSendProjection(
            pending: pendingSendState.entries[lease.reference],
            lastResult: pendingSendState.results[lease.reference]
        )
    }

    /// Queue state for several leases at once, keyed by target session UUID.
    ///
    /// Exists for `wait`, which resumes off the main actor and needs one hop rather than one per
    /// target. Keyed by target session because that is how the response addresses its rows; the
    /// lookup itself is still generation-exact, so a lease whose link was revoked while the wait was
    /// parked simply contributes nothing.
    func pendingSendProjections(
        for leases: [DomainAgentSessionLinkLease]
    ) -> [UUID: AgentSessionLinkPendingSendProjection] {
        var result: [UUID: AgentSessionLinkPendingSendProjection] = [:]
        for lease in leases {
            let projection = pendingSendProjection(for: lease)
            guard !projection.isEmpty else { continue }
            result[lease.target.sessionID] = projection
        }
        return result
    }

    // MARK: Drain

    /// Runs one drain for a freshly installed or replayed entry and reports what it produced.
    ///
    /// A busy target leaves the entry pending and answers `queued`; an already-sendable one delivers
    /// through the ordinary send path and answers with that receipt, which is what makes
    /// `when_sendable` degrade to an immediate send rather than an extra round trip.
    private func drainAndReport(
        reference: DomainAgentSessionLinkReference,
        revision: UUID,
        replaced: Bool,
        duplicate: Bool
    ) async -> QueueOutcome {
        await drainPendingSend(reference: reference)
        if pendingSendState.entries[reference]?.revision == revision {
            return .queued(replaced: replaced, duplicate: duplicate)
        }
        guard let result = pendingSendState.results[reference], result.revision == revision else {
            // Cleared with no retained outcome: the link ended underneath the entry, which is the
            // same answer every other operation on a dead link gives.
            return .send(.rejected(.denied))
        }
        return .send(sendOutcome(for: result.outcome))
    }

    /// Delivers one pending entry, if it is still the current one and the target now accepts it.
    ///
    /// Every drain reauthorizes from scratch. Queue-time authorization proved the *user* asked for
    /// this message; it never proved the link, the endpoint incarnations, or the target's readiness
    /// are still what they were, and all three are re-proven here and again inside the transaction
    /// after every await it crosses.
    private func drainPendingSend(reference: DomainAgentSessionLinkReference) async {
        guard !isFrozenForTermination else {
            pendingSendState.entries.removeValue(forKey: reference)
            return
        }
        guard var entry = pendingSendState.entries[reference], entry.phase == .pending else { return }
        let revision = entry.revision
        // Opening the window also discards whatever it recorded earlier: this drain is about to
        // observe the target and the ledger for itself, so only edges that land from here on are
        // ones it can miss.
        entry.beginDrainWindow()
        pendingSendState.entries[reference] = entry

        let authorization = await authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: entry.observerEndpoint,
            targetSessionID: entry.targetSessionID
        )
        // The authorization suspended; a replacement or cancellation may have landed in that window.
        guard pendingSendState.entries[reference]?.revision == revision else { return }
        guard case let .success(target) = authorization, target.lease.reference == reference else {
            // Either the grant is gone, or a *new* generation now owns this pair. A queued message
            // belongs to the exact generation that admitted it, so it is dropped rather than migrated
            // onto authority the user granted separately.
            clearPendingSend(
                reference: reference,
                revision: revision,
                idempotencyKey: entry.idempotencyKey,
                retaining: nil
            )
            return
        }

        let outcome = await performSend(
            target: target,
            message: entry.message,
            idempotencyKey: entry.idempotencyKey,
            messageDigest: entry.requestDigest,
            workflow: .resolved(entry.workflow),
            commitFence: SendCommitFence(
                willCommit: { [weak self] in
                    self?.beginPendingSendCommit(reference: reference, revision: revision) ?? false
                },
                didCommit: { [weak self] in
                    self?.notePendingSendCommitted(reference: reference, revision: revision)
                }
            ),
            startStopFence: entry.startStopFence
        )
        settlePendingSend(
            reference: reference,
            revision: revision,
            idempotencyKey: entry.idempotencyKey,
            outcome: outcome
        )
    }

    /// The cancellation cutoff.
    ///
    /// Taken synchronously on the main actor immediately before the authority commit hop, and never
    /// re-taken. Everything before it may still be invalidated by replace, cancel, or unlink; nothing
    /// after it may be. That is what makes `too_late` a truthful answer rather than a race: the entry
    /// is already past the point where refusing it would leave the transaction with nothing to do.
    ///
    /// - Returns: `false` when the entry was superseded, in which case the delivery unwinds with no
    ///   transcript mutation at all.
    private func beginPendingSendCommit(
        reference: DomainAgentSessionLinkReference,
        revision: UUID
    ) -> Bool {
        guard var entry = pendingSendState.entries[reference],
              entry.revision == revision,
              entry.phase == .draining
        else { return false }
        entry.phase = .committing
        pendingSendState.entries[reference] = entry
        return true
    }

    private func notePendingSendCommitted(
        reference: DomainAgentSessionLinkReference,
        revision: UUID
    ) {
        guard var entry = pendingSendState.entries[reference], entry.revision == revision else { return }
        entry.phase = .committed
        pendingSendState.entries[reference] = entry
    }

    /// Files one drain's outcome: park the entry for a later event, or end it and retain the single
    /// terminal result the observer can poll.
    private func settlePendingSend(
        reference: DomainAgentSessionLinkReference,
        revision: UUID,
        idempotencyKey: String,
        outcome: SendOutcome
    ) {
        // Past the cutoff the entry has to reach a terminal state. Re-parking it would resurrect a
        // delivery that already answered `too_late` to a cancel, and deliver a message the user
        // asked to stop.
        let crossedCutoff = pendingSendState.entries[reference]
            .map { $0.revision == revision && !$0.phase.isCancellable } ?? false

        func park(_ reason: AgentSessionLinkPendingSend.ParkReason, failure: AgentSessionLinkSendFailure?) {
            guard !crossedCutoff else {
                clearPendingSend(
                    reference: reference,
                    revision: revision,
                    idempotencyKey: idempotencyKey,
                    retaining: failure.map { .failed($0) }
                )
                return
            }
            guard var entry = pendingSendState.entries[reference], entry.revision == revision else { return }
            let releasedMidDrain = entry.park(reason: reason)
            pendingSendState.entries[reference] = entry
            guard releasedMidDrain else { return }
            // The only edge this park waits for already passed, inside the drain that just ended.
            // Re-driving it here is what makes the trigger lossless without a timer: the event is
            // still the sole cause, it is simply consumed one step later than it arrived.
            Task { [weak self] in await self?.drainPendingSend(reference: reference) }
        }

        func clear(_ retained: AgentSessionLinkPendingSendOutcome?) {
            clearPendingSend(
                reference: reference,
                revision: revision,
                idempotencyKey: idempotencyKey,
                retaining: retained
            )
        }

        switch outcome {
        case let .receipt(receipt):
            clear(.delivered(receipt))
        case let .blocked(failure):
            switch failure {
            case .targetNotIdle, .targetLoading, .providerSwitchUnconfirmed:
                // The target became busy or is still hydrating. Nothing was mutated, so the entry
                // waits for the next accepted readiness publication rather than retrying on a timer.
                park(.targetReadiness, failure: failure)
            case .workflowUnavailable, .persistenceFailed, .persistenceIndeterminate, .targetRestoreUnavailable, .targetCreationIncomplete,
                 .providerHandoverDoesNotFit, .providerHandoverNeedsReview, .targetSubscriptionReadOnly:
                // Terminal for this entry. `persistence_failed` is retryable by the caller, but only
                // by explicitly queuing again — never by a background loop over failing storage.
                clear(.failed(failure))
            case .notSupported, .noProviderSession:
                assertionFailure("A queued send cannot produce a compaction-only outcome.")
                clear(.failed(failure))
            case .managementRevoked, .targetAwaitingInteraction, .targetBusy, .targetStopped,
                 .steerUnavailable, .steerNotAccepted, .steerUnconfirmed:
                // Steer-only outcomes: a queued `send` never produces them. Settle rather than loop.
                clear(.failed(failure))
            case .endpointClaim:
                // The local claim can disappear without losing the grant or either endpoint.
                // Keep its terminal refusal visible in poll instead of dropping the diagnosis.
                clear(.failed(failure))
            case .endpointInvalidated, .endpointHost, .endpointProbeHost, .endpointSession, .endpointObserver,
                 .endpointTarget, .endpointWindow, .endpointWorkspace,
                 .endpointMissingWorkspace, .endpointReadiness, .endpointStopFence,
                 .endpointPostSession, .endpointPostObserver, .endpointPostTarget,
                 .endpointPostWindow, .endpointPostReadiness, .linkRevoked, .shuttingDown:
                // The link, an endpoint, or the process is gone, so there is no surviving `poll` a
                // retained result could ever be read through. This also covers the cutoff refusal:
                // the entry was already replaced or cancelled, and the guard below drops the write.
                clear(nil)
            }
        case let .rejected(rejection):
            switch rejection {
            case .sendAlreadyInProgress:
                park(.sendInProgress, failure: nil)
            case .deliveryLedgerFull:
                park(.ledgerSaturated, failure: nil)
            case .idempotencyConflict:
                clear(.rejected(.idempotencyConflict))
            case .deliveryLedgerExhausted:
                // Permanent for this generation: retained outcomes are released only by revoking a
                // link or restarting, so waiting cannot clear it and retrying only re-rejects.
                clear(.rejected(.deliveryLedgerExhausted))
            case .denied, .shuttingDown:
                clear(nil)
            }
        case .workflowUnavailable:
            // Unreachable: a queued drain hands the transaction an already-resolved workflow and
            // never performs a lookup. Fail closed rather than leave the entry pending forever on an
            // outcome this path cannot produce.
            assertionFailure("A queued oversight send resolved a workflow reference at delivery time.")
            clear(nil)
        }
    }

    private func clearPendingSend(
        reference: DomainAgentSessionLinkReference,
        revision: UUID,
        idempotencyKey: String,
        retaining outcome: AgentSessionLinkPendingSendOutcome?
    ) {
        guard pendingSendState.entries[reference]?.revision == revision else { return }
        pendingSendState.entries.removeValue(forKey: reference)
        guard let outcome else { return }
        pendingSendState.results[reference] = AgentSessionLinkPendingSendResult(
            revision: revision,
            idempotencyKey: idempotencyKey,
            outcome: outcome,
            settledAt: now()
        )
    }

    private func sendOutcome(for outcome: AgentSessionLinkPendingSendOutcome) -> SendOutcome {
        switch outcome {
        case let .delivered(receipt):
            .receipt(receipt)
        case let .failed(failure):
            .blocked(failure)
        case let .rejected(rejection):
            .rejected(rejection.sendRejection)
        }
    }

    // MARK: Drain triggers

    /// A changed target publication can resume delivery or settle input when a target becomes read-only.
    func notePendingSendReadiness(forTargetSession sessionID: UUID) {
        let references = pendingSendState.entries
            .filter { $0.value.targetSessionID == sessionID }
            .map(\.key)
        for reference in references {
            notePendingSendTrigger(
                on: reference,
                releasing: AgentSessionLinkPendingSend.parkReasonsReleasedByTargetReadiness
            )
        }
    }

    /// Settlement trigger.
    ///
    /// Same-link settlement releases an entry parked on `send_already_in_progress`; settlement on
    /// *any* link may free an authority-wide in-flight slot, so entries parked by that saturation are
    /// retried across links. Detached rather than awaited so one settlement cannot recurse into the
    /// call stack of the send that produced it.
    func notePendingSendLedgerSettled(on reference: DomainAgentSessionLinkReference) {
        for candidate in Array(pendingSendState.entries.keys) {
            notePendingSendTrigger(
                on: candidate,
                releasing: AgentSessionLinkPendingSend.parkReasonsReleased(
                    bySendSettlementOn: reference,
                    forEntryOn: candidate
                )
            )
        }
    }

    /// Delivers one drain trigger to one entry, losslessly.
    ///
    /// A parked entry is drained now. An entry whose drain is already in flight cannot be scheduled
    /// — and is exactly the entry that can lose the edge, because the drain reads its inputs before
    /// the event and decides how to park after it — so the trigger is recorded on it instead and
    /// consumed by that drain's own park. Past the cancellation cutoff there is nothing to deliver:
    /// the entry must reach a terminal state and can never park again.
    private func notePendingSendTrigger(
        on reference: DomainAgentSessionLinkReference,
        releasing reasons: Set<AgentSessionLinkPendingSend.ParkReason>
    ) {
        guard var entry = pendingSendState.entries[reference] else { return }
        switch entry.phase {
        case .pending:
            guard reasons.contains(entry.parkReason) else { return }
            Task { [weak self] in await self?.drainPendingSend(reference: reference) }
        case .draining:
            entry.noteMissedDrainTriggers(reasons)
            pendingSendState.entries[reference] = entry
        case .committing, .committed:
            break
        }
    }

    // MARK: Lifecycle release

    /// Drops every entry and retained outcome a set of revocations ended.
    func releasePendingSends(after notices: [DomainAgentSessionLinkRevocationNotice]) {
        for notice in notices {
            let reference = DomainAgentSessionLinkReference(
                linkID: notice.linkID,
                generation: notice.generation
            )
            pendingSendState.entries.removeValue(forKey: reference)
            pendingSendState.results.removeValue(forKey: reference)
        }
    }

    /// Reconciles the map against authoritative membership.
    ///
    /// Revocation notices reach `reconcile(after:)` on every in-process path, but the change feed
    /// that backs some of them is lossy by design, so a stranded entry has to be impossible rather
    /// than merely unlikely. Each entry is re-checked against the authority directly rather than
    /// against a membership set captured earlier in the pass: a set read before an admission would
    /// drop the entry that admission had just installed.
    func reconcilePendingSends() async {
        // Snapshotted before the authority reads below, and only these entries are eligible to be
        // dropped. An entry admitted *during* those reads belongs to a link this pass never asked
        // about, so judging it by the membership this pass collected would delete the message a
        // caller was just told is queued.
        let audited = pendingSendState.entries
        guard !audited.isEmpty else { return }
        var active: Set<DomainAgentSessionLinkReference> = []
        var queried: Set<UUID> = []
        for entry in audited.values {
            guard queried.insert(entry.observerEndpoint.sessionID).inserted else { continue }
            for item in await authority.links(forObserver: entry.observerEndpoint.sessionID).items {
                active.insert(DomainAgentSessionLinkReference(
                    linkID: item.linkID,
                    generation: item.generation
                ))
            }
        }
        for (reference, entry) in audited where !active.contains(reference) {
            // Revision-checked as well, so a replacement installed during the reads survives even
            // though its predecessor was the entry this pass audited.
            guard pendingSendState.entries[reference]?.revision == entry.revision else { continue }
            pendingSendState.entries.removeValue(forKey: reference)
            pendingSendState.results.removeValue(forKey: reference)
        }
    }
}
