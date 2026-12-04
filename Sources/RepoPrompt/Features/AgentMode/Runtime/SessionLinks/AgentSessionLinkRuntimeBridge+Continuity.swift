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
    // MARK: - Persistence presentation

    /// Current durable-oversight level. Read by the owning window when it rebuilds Oversee props.
    var currentPersistencePresentation: AgentSessionOversightPersistencePresentation {
        persistencePresentation
    }

    func publishPersistencePresentation() {
        persistencePresentation.hasPendingCleanupRetry = launchCoordinator?.hasPendingCleanup ?? false
        host?.agentSessionLinkPublishPersistencePresentation(persistencePresentation)
    }

    /// Records a bounded, identifier-free warning and repaints every window.
    func reportPersistenceWarning(id: String, message: String, canRetrySessionSettlement: Bool = false) {
        guard persistencePresentation.appendWarning(id: id, message: message, canRetrySessionSettlement: canRetrySessionSettlement) else {
            publishPersistencePresentation()
            return
        }
        publishPersistencePresentation()
    }

    /// Dismisses the app-level warnings the user is currently looking at.
    ///
    /// It never discards pending cleanup: the disk work is still owed, and **Retry saving** is how the
    /// user asks for it. Clearing the message must not clear the obligation.
    func dismissPersistenceWarnings(ids: Set<String>) {
        guard persistencePresentation.dismissWarnings(ids: ids) else { return }
        publishPersistencePresentation()
    }

    func retrySessionSettlement(warningID: String) async {
        guard !isFrozenForTermination,
              persistencePresentation.warnings.contains(where: { $0.id == warningID && $0.canRetrySessionSettlement }) else { return }
        await host?.retryRetainedAgentHostDrain(warningID: warningID)
    }

    /// One of the few permitted cleanup retry triggers.
    func retryPendingIntentCleanup() async {
        guard !isFrozenForTermination else { return }
        await launchCoordinator?.retryPendingCleanup()
        publishPersistencePresentation()
    }

    // MARK: - Reconciliation triggers

    /// Re-reads the outer restore topology and marks launch reconciliation dirty.
    ///
    /// Called on attach, window registration/unregistration, restore-gate transitions, and discovery
    /// completion. The event never carries state; the coordinator always rereads the level snapshot.
    func noteTopologyMayHaveChanged() {
        guard !isFrozenForTermination else { return }
        requestCandidatePresentationRefresh()
        guard let launchCoordinator else { return }
        if let host {
            launchCoordinator.updateTopologyState(host.agentSessionLinkRestoreTopologyState())
        }
        launchCoordinator.markDirty()
    }

    /// An eligibility input changed with no authority event behind it.
    ///
    /// Two consumers: launch reconciliation (a waiting intent may now be establishable), and an eager
    /// re-audit of *existing* grants. The second matters because a session can lose the capability to
    /// oversee — MCP control attaching, the effective task-label role changing — without its endpoint
    /// identity changing at all, so neither the stale-endpoint sweep nor identity revalidation would
    /// ever notice.
    func noteCandidateReadinessChanged() {
        guard !isFrozenForTermination else { return }
        launchCoordinator?.markDirty()
        requestCandidatePresentationRefresh()
        guard !knownObserverEndpoints.isEmpty else { return }
        Task { @MainActor [weak self] in
            await self?.auditObserverEligibility()
        }
    }

    /// Revokes the outbound grants of every known observer that permanently lost the capability.
    ///
    /// Transient states (hydrating, rebinding) are deliberately left alone: revoking a healthy link
    /// every time the user reloads a thread would destroy exactly the relationship this feature
    /// exists to keep.
    private func auditObserverEligibility() async {
        guard !isFrozenForTermination, let host else { return }
        for endpoint in knownObserverEndpoints {
            guard let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else { continue }
            guard AgentSessionLinkEndpointEligibility.observerOperationEligibility(
                candidate.eligibilityInput,
                roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
            ) == .disqualified else {
                continue
            }
            await revokeOutboundLinks(
                observerEndpoint: candidate.domainEndpoint,
                reason: .observerNoLongerEligible
            )
        }
    }

    #if DEBUG
        /// Test seam: drains the launch coordinator's queued reconciliation.
        func test_settleLaunchReconciliation() async {
            await launchCoordinator?.settle()
        }

        func test_launchEntryState(
            for pair: AgentSessionOversightIntent
        ) -> AgentSessionOversightLaunchCoordinator.EntryState? {
            launchCoordinator?.state(for: pair)
        }

        func test_launchReservationStartCount() -> Int {
            launchCoordinator?.reservationStartCount ?? 0
        }

        func test_launchRefusedEstablishmentCount(for pair: AgentSessionOversightIntent) -> Int {
            launchCoordinator?.refusedEstablishmentCount(for: pair) ?? 0
        }

        /// Test seam: runs the eager observer-eligibility audit synchronously.
        ///
        /// `noteCandidateReadinessChanged()` fires it from a detached task because its callers are
        /// synchronous `didSet` hooks; a test needs it settled before asserting.
        func test_auditObserverEligibility() async {
            await auditObserverEligibility()
        }
    #endif

    /// Live admission never opens or awaits the continuity database. Bootstrap/background save
    /// notifications own diagnostics; a stalled file cannot delay a real user-approved task.
    func intentContinuityLookup() -> IntentContinuityLookup {
        guard let intentStore else { return .noDurableLayer }
        return .available(intentStore)
    }

    /// Whether this establishment's durable token is still the current one for its pair.
    ///
    /// Re-read at every authority hop. A token that stopped being current means a Stop, a lifecycle
    /// cleanup, or a deletion already retired this attempt, and it must not go on to reserve,
    /// activate, or keep a grant.
    func tokenIsCurrent(_ token: AgentSessionOversightIntentToken?) async -> Bool {
        guard let token else { return true }
        guard let intentStore else { return false }
        return await intentStore.isCurrent(token)
    }

    /// Linearization fence between establishment and durable deletion.
    ///
    /// An attempt already in progress when establishment reaches a hop is reversible, so the same
    /// establishment waits for it rather than retiring intent. Failure resumes ordinary eligibility;
    /// commit returns `false`. The final state recheck is synchronous on MainActor, so a new attempt
    /// cannot begin between that check and this method returning.
    func deletionFenceAllowsEstablishment(_ pair: AgentSessionOversightIntent) async -> Bool {
        let registry = AgentSessionDeletionRegistry.shared
        let sessionIDs = [pair.observerSessionID, pair.targetSessionID]
        while true {
            for sessionID in sessionIDs {
                if registry.isDeletionInProgress(sessionID: sessionID) {
                    _ = await registry.waitForDeletionAttemptToSettle(sessionID: sessionID)
                }
                if registry.isPermanentlyDeleted(sessionID: sessionID) { return false }
            }
            // An attempt can begin while the other endpoint's waiter was suspended. Loop until both
            // endpoints are simultaneously stable in one MainActor turn.
            if sessionIDs.contains(where: { registry.isDeletionInProgress(sessionID: $0) }) {
                continue
            }
            return !sessionIDs.contains(where: { registry.isPermanentlyDeleted(sessionID: $0) })
        }
    }

    // MARK: - Termination freeze and bounded settlement

    /// Whether the process has entered its synchronous termination freeze.
    var isFrozenForShutdown: Bool {
        isFrozenForTermination
    }

    /// One named, injectable total deadline for intent settlement. A shutdown bound, not a poll.
    ///
    /// `nonisolated` so it can serve as a default argument: a MainActor-isolated constant cannot be
    /// evaluated in the nonisolated context a default argument expression lives in.
    nonisolated static let defaultIntentSettlementSeconds: TimeInterval = 2

    /// Synchronous freeze. Idempotent, and safe to call from `applicationWillTerminate`.
    ///
    /// After this, no Add/Stop/cleanup is admitted, launch reconciliation stops, and every teardown
    /// callback is barred from deleting durable intent — quitting must preserve the user's saved
    /// oversight, not tear it down one window-close notification at a time.
    func freezeForTermination() {
        guard !isFrozenForTermination else { return }
        ServerNetworkManager.catalogAdvertisementDidChange()
        isFrozenForTermination = true
        // The deletion registry owns reported per-session removals. Closing its admission and
        // checking both disk attempts and commit callbacks in this same MainActor turn proves that
        // no later reported removal can invalidate a clean scope seal. If anything is pending, leave the
        // scope document open and require fresh approval next launch. Ephemeral fixtures have no
        // scope document to seal and must not freeze the process-global deletion fixture.
        let mayRestoreScopes = delegationScopes.availability == .ready
            && AgentSessionDeletionRegistry.shared.freezeNewDeletionAdmissionForTermination()
        delegationScopes.freezeForTermination(allowRestoration: mayRestoreScopes)
        // Presentation-only work is dropped rather than drained: a queued projection repaint has no
        // durable or agent-visible consequence, so nothing about quitting has to wait for it.
        pendingMonitorTargetEndpoints.removeAll()
        pendingMonitorObserverEndpoints.removeAll()
        monitorSeenByReference.removeAll()
        menuCatalog = nil
        sidebarObserverIndex = nil
        projectedEndpoints.removeAll()
        // Queued sends die with the process by design. They are pre-authorization for a delivery the
        // user is not present for, and quitting ends the turn that authorized them; nothing about a
        // queued message is expected back next launch.
        pendingSendsByReference.removeAll()
        pendingSendResultsByReference.removeAll()
        // Queued notices die with the process by design: they were only ever owed to a *future*
        // naturally started turn, and quitting means there is none.
        passiveNoticesByObserver.removeAll()
        monitorProjectionRefreshTask?.cancel()
        launchCoordinator?.freeze()
        // In-flight establishment is marked shutting-down. Cancellation is only the wake-up: none of
        // the authority or store calls below check it, so the fence that actually holds is the
        // freeze recheck every phase of `performFreshEstablishment` performs before it reserves,
        // activates, or reports success.
        for task in establishmentTasks.values {
            task.cancel()
        }
        for entry in laneCreationTasks.values {
            entry.task.cancel()
        }
        laneCreationTasks.removeAll()
    }

    /// Waits, within one total deadline, for pre-freeze Add/Stop transactions to reach a settled
    /// durable state, then confirms the store's ordering.
    ///
    /// The deadline is total and the losing branch is never awaited: a transaction stuck behind a
    /// hung filesystem must not hold up quit. Anything unsettled is logged as a count and abandoned;
    /// live action results and continuity-save acknowledgement are reported separately.
    func settleIntentTransactions(
        deadlineSeconds: TimeInterval = AgentSessionLinkRuntimeBridge.defaultIntentSettlementSeconds
    ) async {
        freezeForTermination()
        // One absolute deadline for the whole sequence, not one per phase. A non-registered store
        // operation — a launch cleanup, a deletion cleanup, a bootstrap load, or a writer already
        // occupying the store actor — could otherwise hold termination open indefinitely inside the
        // barrier, which is the one phase that has no work of its own to abandon.
        let deadline = Date().addingTimeInterval(max(0, deadlineSeconds))
        var reachedDeadline = false

        if !registeredTransactionIDs.isEmpty {
            let transactionsSettled = await awaitRegisteredTransactions(deadline: deadline)
            reachedDeadline = !transactionsSettled
        }
        if !reachedDeadline {
            // Exactly one retry of cleanup that was already queued before the freeze. Nothing new is
            // admitted here: `retryPendingCleanup` only walks entries that already owe a write.
            let cleanupSettled = await withinDeadline(deadline) { [weak self] in
                await self?.launchCoordinator?.retryPendingCleanup(ignoringFreeze: true)
            }
            reachedDeadline = !cleanupSettled
        }
        if !reachedDeadline {
            // Await the current outbox attempt. A failed save remains observable and is not
            // represented as durable; do not hold quit open for an unbounded retry loop.
            let barrierSettled = await withinDeadline(deadline) { [weak self] in
                await self?.intentStore?.serializationBarrier()
            }
            reachedDeadline = !barrierSettled
        }
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.termination",
                fields: [
                    "outcome": reachedDeadline ? "deadline_reached" : "settled",
                    "unsettledTransactions": String(registeredTransactionIDs.count),
                    "pendingCleanup": String(launchCoordinator?.hasPendingCleanup == true ? 1 : 0)
                ]
            )
        #endif
    }

    /// Waits for every pre-freeze Add/Stop transaction, or gives up at the total deadline.
    ///
    /// - Returns: `false` when the deadline elapsed first.
    private func awaitRegisteredTransactions(deadline: Date) async -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        let timeout = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            } catch {
                return
            }
            self?.resumeIntentSettlement(timedOut: true)
        }
        let timedOut = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // Runs synchronously on MainActor before suspension, so this cannot miss a transaction
            // that finished between the check above and the store below.
            if registeredTransactionIDs.isEmpty {
                continuation.resume(returning: false)
            } else {
                intentSettlementContinuation = continuation
            }
        }
        timeout.cancel()
        return !timedOut
    }

    /// Runs one shutdown phase, abandoning it when the total deadline elapses first.
    ///
    /// The losing branch is never awaited and never structurally joined: a phase stuck behind a hung
    /// filesystem must not hold up quit. Only acknowledged row commits are durable; a successful
    /// live decision by itself is not a continuity-save acknowledgement.
    ///
    /// - Returns: `false` when the deadline elapsed before the phase completed.
    private func withinDeadline(
        _ deadline: Date,
        _ operation: @escaping @MainActor () async -> Void
    ) async -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        var timeout: Task<Void, Never>?
        let completed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let gate = TransactionSettlementGate(continuation)
            timeout = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                } catch {
                    return
                }
                gate.finish(false)
            }
            Task { @MainActor in
                await operation()
                gate.finish(true)
            }
        }
        timeout?.cancel()
        return completed
    }

    /// Registers one user-facing durable transaction for bounded shutdown settlement.
    func registerTransaction() -> UUID {
        let id = UUID()
        registeredTransactionIDs.insert(id)
        return id
    }

    func finishTransaction(_ id: UUID) {
        registeredTransactionIDs.remove(id)
        guard registeredTransactionIDs.isEmpty else { return }
        resumeIntentSettlement(timedOut: false)
    }

    /// One-shot, MainActor-guarded resume shared by the completion and deadline branches.
    private func resumeIntentSettlement(timedOut: Bool) {
        guard let continuation = intentSettlementContinuation else { return }
        intentSettlementContinuation = nil
        continuation.resume(returning: timedOut)
    }

    // MARK: - Durable-intent lifetime policy

    static func durableIntentPolicy(
        for reason: DomainAgentSessionLinkRevocationReason
    ) -> DurableIntentPolicy {
        AgentSessionLinkDurableIntentPolicy.policy(for: reason)
    }

    /// Applies the durable-intent policy for a batch of revocations.
    ///
    /// Ordering is the security contract: the authority revocation already happened before this runs,
    /// so a disk failure here can never leave a live grant behind. Removal is always expected-token,
    /// captured with the reference before the authority call, so a stale owner cannot delete an intent
    /// a newer token reasserted.
    func settleDurableIntent(
        after notices: [DomainAgentSessionLinkRevocationNotice],
        capturedBookkeeping: [DomainAgentSessionLinkReference: ReferenceBookkeeping]
    ) async {
        guard !notices.isEmpty else { return }
        for notice in notices {
            let reference = DomainAgentSessionLinkReference(
                linkID: notice.linkID,
                generation: notice.generation
            )
            let activityLink = AgentSessionLinkActivityRecorder.Link(
                id: notice.linkID, generation: notice.generation,
                observer: notice.observerSessionID, target: notice.targetSessionID
            )
            // Read from the caller's *pre-hop* capture, never from the mutable table. Every
            // invalidation entry point crosses at least one reentrant actor hop before it gets here,
            // and a concurrent Stop, re-add, or rebind can remove or replace this reference's
            // bookkeeping in that window — leaving this owner to either skip its own removal or act
            // on a mapping newer work installed.
            let bookkeeping = capturedBookkeeping[reference]
            defer {
                if let bookkeeping, bookkeepingByReference[reference] == bookkeeping {
                    bookkeepingByReference.removeValue(forKey: reference)
                }
            }
            guard let bookkeeping else { continue }
            guard Self.durableIntentPolicy(for: notice.reason) == .removeIntent else { continue }
            // Termination freeze overrides later teardown callbacks: quitting tears every window down,
            // and honouring those notices would erase exactly the state quit is meant to preserve.
            guard !isFrozenForTermination else { continue }
            guard let token = bookkeeping.token, let intentStore else {
                launchCoordinator?.noteRevocation(
                    pair: bookkeeping.pair,
                    assertedAt: bookkeeping.assertionGeneration,
                    preservesIntent: false
                )
                continue
            }

            #if DEBUG
                await test_beforeDurableIntentSettlement?(bookkeeping.pair)
            #endif
            // The authority hop happened before this method. Entering the same pair lane Add holds
            // prevents a later reassertion from interleaving with the write; the assertion generation
            // compares out a reassertion that already completed during that authority hop.
            let receipt: AgentSessionOversightIntentMutationReceipt? = await withPairRetirementLane(bookkeeping.pair) {
                guard !self.preservesClose(reference, bookkeeping: bookkeeping, reason: notice.reason) else { return nil }
                // Submitted removal cannot be retracted: end close-capture eligibility before the hop.
                if self.bookkeepingByReference[reference] == bookkeeping {
                    self.bookkeepingByReference.removeValue(forKey: reference)
                }
                let receipt = await intentStore.remove(
                    bookkeeping.pair,
                    ifCurrent: token,
                    assertedAt: bookkeeping.assertionGeneration
                )
                switch receipt.outcome {
                case .applied, .unchanged, .absent:
                    self.activityRecorder?.retire(activityLink)
                case .tokenMismatch, .writeFailed, .blocked:
                    break
                }
                #if DEBUG
                    await self.test_afterDurableIntentRemoval?()
                #endif
                return receipt
            }
            guard let receipt,
                  !preservesClose(reference, bookkeeping: bookkeeping, reason: notice.reason)
            else { continue }
            switch receipt.outcome {
            case .applied, .unchanged, .absent:
                launchCoordinator?.noteRevocation(
                    pair: bookkeeping.pair,
                    assertedAt: bookkeeping.assertionGeneration,
                    preservesIntent: false
                )
            case .tokenMismatch:
                // Same-token explicit reassertion won. It owns both the durable row and any replacement
                // grant; stale lifecycle work must not terminalize either one.
                continue
            case .writeFailed, .blocked:
                // Authority stays revoked. The saved row survives and may be restored next launch, so
                // the user is told rather than left with a silent inconsistency.
                queueFailedIntentCleanup(bookkeeping)
            }
        }
    }

    func queueFailedIntentCleanup(_ bookkeeping: ReferenceBookkeeping) {
        guard let token = bookkeeping.token else { return }
        launchCoordinatorIfNeeded().noteCleanupPending(
            pair: bookkeeping.pair, token: token, assertedAt: bookkeeping.assertionGeneration
        )
        reportPersistenceWarning(
            id: AgentSessionOversightWarningID.cleanupFailed,
            message: AgentSessionOversightPersistenceCopy.automaticCleanupFailed
        )
    }

    func noteOversightWindowClosing(windowID: Int) {
        guard !isFrozenForTermination else { return }
        for (reference, bookkeeping) in bookkeepingByReference {
            let closing = [bookkeeping.observerEndpoint, bookkeeping.targetEndpoint]
                .filter { $0.windowID == windowID }
            guard !closing.isEmpty, let token = bookkeeping.token,
                  let generation = bookkeeping.assertionGeneration
            else { continue }
            launchCoordinatorIfNeeded().noteWindowClose(
                pair: bookkeeping.pair, token: token, assertedAt: generation,
                reference: reference
            )
        }
    }

    private func preservesClose(
        _ reference: DomainAgentSessionLinkReference,
        bookkeeping: ReferenceBookkeeping,
        reason: DomainAgentSessionLinkRevocationReason
    ) -> Bool {
        reason != .userRequested && reason != .sessionDeleted
            && launchCoordinator?.preservesClosedReference(
                reference, pair: bookkeeping.pair, token: bookkeeping.token,
                assertedAt: bookkeeping.assertionGeneration
            ) == true
    }

    // MARK: - Durable deletion fence

    /// A session's durable deletion committed. Irreversible, so this never reports failure upward.
    ///
    /// Runtime authority is invalidated first and UUID-wide: the transcript is gone, so no incarnation
    /// of that UUID in any window may still be read through a grant. Only then is durable intent
    /// removed, and a disk failure there is recorded as a warning rather than pretending the deletion
    /// rolled back.
    func handleCommittedSessionDeletion(_ sessionID: UUID, origin: AgentSessionDeletionOrigin, fileRemoved: Bool?) async {
        creatorNames.remove(sessionID)
        host?.agentSessionLinkPublishCreatorNames(creatorNames.snapshot)
        // Revoke synchronously before the first suspension. The deletion registry retains its
        // commit task through this callback, so an overlapping quit cannot seal stale scope intent.
        delegationScopes.revokeAll(involving: sessionID, origin: origin, fileRemoved: fileRemoved)
        await invalidateSession(sessionID, reason: .sessionDeleted)
        guard !isFrozenForTermination, let intentStore else { return }
        // `removeAll` snapshots every attempted current token and assertion generation in the same
        // actor turn as the write. A separate read would leave a hop where an intervening row could be
        // missed by both the failed mutation and retry bookkeeping.
        let receipt = await intentStore.removeAll(containing: sessionID)
        for transition in receipt.transitions {
            // Committed deletion is process-lifetime authority, so it terminalizes unconditionally.
            launchCoordinator?.noteRevocation(
                pair: transition.pair,
                assertedAt: nil,
                preservesIntent: false
            )
        }
        switch receipt.outcome {
        case .writeFailed, .blocked:
            let coordinator = launchCoordinatorIfNeeded()
            for (pair, attempted) in receipt.attemptedCurrentByPair {
                coordinator.noteCleanupPending(
                    pair: pair,
                    token: attempted.token,
                    assertedAt: attempted.assertionGeneration
                )
            }
            reportPersistenceWarning(
                id: AgentSessionOversightWarningID.cleanupFailed,
                message: AgentSessionOversightPersistenceCopy.automaticCleanupFailed
            )
            publishPersistencePresentation()
        case .applied, .unchanged, .absent, .tokenMismatch:
            break
        }
    }

    /// Refuses both endpoints of a pair whose session is being, or has been, durably deleted.
    static func deletionRefusal(for pair: AgentSessionOversightIntent) -> AgentMonitorAddOutcome? {
        let registry = AgentSessionDeletionRegistry.shared
        // Admission, not retirement: a running attempt refuses new oversight without implying the
        // session is gone, and only a committed tombstone ever ends a saved relationship.
        if registry.blocksNewOversight(sessionID: pair.observerSessionID) {
            return .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason)
        }
        if registry.blocksNewOversight(sessionID: pair.targetSessionID) {
            return .failed(.closing)
        }
        return nil
    }

    // MARK: - Pair lanes

    #if DEBUG
        /// Debug-only, opt-in `(pair, token)` lane transitions, shared with window/workspace restore
        /// instrumentation.
        ///
        /// Only the lane outcome and truncated endpoint prefixes are emitted. Full session UUIDs,
        /// session names, transcript content, delivered messages, and worktree/backup paths are never
        /// written here — this is the surface that carries another session's transcript, so its
        /// diagnostics stay strictly structural.
        func logPairLane(pair: AgentSessionOversightIntent, outcome: String) {
            restorePerfRecorder.event(
                "oversight.pairLane",
                fields: [
                    "outcome": outcome,
                    "observer": restorePerfRecorder.shortID(pair.observerSessionID),
                    "target": restorePerfRecorder.shortID(pair.targetSessionID)
                ]
            )
        }
    #endif

    /// Blocks until this pair has no in-flight retirement.
    ///
    /// Unbounded, because every durable removal for a pair now runs in this lane: a bounded spin
    /// would let an Add proceed while a later retirement was still installed, which is precisely the
    /// overlap the lane exists to prevent. Termination is unaffected — quitting freezes admission
    /// rather than waiting here.
    func awaitPairRetirement(_ pair: AgentSessionOversightIntent) async {
        while let lane = pairRetirementBarriers[pair] {
            await lane.task.value
            // A lane releases itself before its task finishes, so a surviving entry is normally a
            // *newer* lane and must also be waited for. Finding the same identity means the release
            // was lost; clearing it here is the only branch that could otherwise spin.
            guard pairRetirementBarriers[pair]?.id != lane.id else {
                pairRetirementBarriers.removeValue(forKey: pair)
                return
            }
        }
    }

    /// Runs one pair-exclusive durable mutation as this pair's retirement lane.
    ///
    /// Every durable removal a pair can suffer — user Stop, automatic launch retirement, and the
    /// **Retry saving** cleanup — goes through here, and Add holds the same lane across its insert.
    /// Without that, a cleanup already suspended on the store actor would still commit its
    /// expected-token removal after an explicit Add reused the very token it holds, deleting the
    /// intent the user just reasserted.
    func withPairRetirementLane<T: Sendable>(
        _ pair: AgentSessionOversightIntent,
        operation: @escaping @MainActor () async -> T
    ) async -> T {
        await awaitPairRetirement(pair)
        let id = UUID()
        let work = Task { @MainActor [weak self] in
            let value = await operation()
            self?.releasePairRetirementLane(pair, id: id)
            return value
        }
        // Installed synchronously, before the first suspension, so a concurrent caller can never
        // observe an unlaned window between the lane's creation and its registration.
        pairRetirementBarriers[pair] = PairRetirementLane(
            id: id,
            task: Task { @MainActor in _ = await work.value }
        )
        return await work.value
    }

    private func releasePairRetirementLane(_ pair: AgentSessionOversightIntent, id: UUID) {
        guard pairRetirementBarriers[pair]?.id == id else { return }
        pairRetirementBarriers.removeValue(forKey: pair)
    }

    /// Runs one complete Add or restoration at a time for a semantic UUID pair.
    ///
    /// The retirement lane alone cannot provide this ownership boundary because it deliberately ends
    /// after durable insertion. This lane remains held through authority establishment and any outer
    /// compensation, so another incarnation cannot reassert the token or reserve a sibling grant in
    /// the gap before the first relationship becomes active.
    func withPairEstablishmentLane<T: Sendable>(
        _ pair: AgentSessionOversightIntent,
        operation: @escaping @MainActor () async -> T
    ) async -> T {
        while let lane = pairEstablishmentBarriers[pair] {
            #if DEBUG
                await test_beforePairEstablishmentWait?(pair)
            #endif
            await lane.task.value
            guard pairEstablishmentBarriers[pair]?.id != lane.id else {
                pairEstablishmentBarriers.removeValue(forKey: pair)
                break
            }
        }
        let id = UUID()
        let work = Task { @MainActor [weak self] in
            let value = await operation()
            self?.releasePairEstablishmentLane(pair, id: id)
            return value
        }
        pairEstablishmentBarriers[pair] = PairEstablishmentLane(
            id: id,
            task: Task { @MainActor in _ = await work.value }
        )
        return await work.value
    }

    private func releasePairEstablishmentLane(_ pair: AgentSessionOversightIntent, id: UUID) {
        guard pairEstablishmentBarriers[pair]?.id == id else { return }
        pairEstablishmentBarriers.removeValue(forKey: pair)
    }

    /// Starts or joins the `(pair, token)` establishment.
    func establish(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?,
        proof: AgentSessionOversightRestorationProof? = nil,
        expectedEndpoints: AddEndpointExpectations = AddEndpointExpectations(observer: nil, target: nil),
        preservingActivity: Bool
    ) async -> EstablishmentResult {
        let key = EstablishmentKey(
            pair: pair,
            token: token,
            expectedEndpoints: expectedEndpoints
        )
        if let existing = establishmentTasks[key] {
            #if DEBUG
                logPairLane(pair: pair, outcome: "joined")
            #endif
            let result = await validateCompletedEstablishment(
                existing.value,
                pair: pair,
                token: token,
                proof: proof,
                expectedEndpoints: expectedEndpoints,
                preserveOnExpectationMismatch: true
            )
            // Same-token explicit assertions join one establishment. Adopt the newer assertion only
            // after the older task finished writing its bookkeeping, so it cannot overwrite us.
            if result.outcome.failureMessage == nil, let reference = result.reference,
               let observerEndpoint = result.observerEndpoint, let targetEndpoint = result.targetEndpoint
            {
                bookkeepingByReference[reference] = ReferenceBookkeeping(
                    pair: pair,
                    token: token,
                    assertionGeneration: generation,
                    observerEndpoint: observerEndpoint,
                    targetEndpoint: targetEndpoint
                )
            }
            return result
        }
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return EstablishmentResult(outcome: .rejected(message: Self.unavailableMessage))
            }
            return await performFreshEstablishment(
                pair: pair,
                token: token,
                assertedAt: generation,
                proof: proof,
                expectedEndpoints: expectedEndpoints
            )
        }
        establishmentTasks[key] = task
        // Membership must advance the sample witness before any suspension, independently of
        // the earlier cap admission/target assignment and the later outer compensation/defer.
        if expectedEndpoints.laneCreationActivation != nil {
            laneCreationCapGeneration[pair.observerSessionID, default: 0] &+= 1
        }
        #if DEBUG
            if expectedEndpoints.laneCreationActivation != nil {
                await test_afterActivationBackedEstablishmentMutation?(pair, true)
            }
            logPairLane(pair: pair, outcome: "inserted")
        #endif
        let outcome = await validateCompletedEstablishment(
            task.value,
            pair: pair,
            token: token,
            proof: proof,
            expectedEndpoints: expectedEndpoints,
            preserveOnExpectationMismatch: false
        )
        if case .added = outcome.outcome, let reference = outcome.reference {
            activityRecorder?.bind(
                .init(
                    id: reference.linkID,
                    generation: reference.generation,
                    observer: pair.observerSessionID,
                    target: pair.targetSessionID
                ),
                preservingHistory: preservingActivity
            )
        }
        if establishmentTasks[key] == task {
            establishmentTasks.removeValue(forKey: key)
            if expectedEndpoints.laneCreationActivation != nil {
                laneCreationCapGeneration[pair.observerSessionID, default: 0] &+= 1
            }
            #if DEBUG
                if expectedEndpoints.laneCreationActivation != nil {
                    await test_afterActivationBackedEstablishmentMutation?(pair, false)
                }
            #endif
        }
        return outcome
    }

    /// Final caller-side fence after the retained task completes.
    ///
    /// Task completion and the awaiting continuation are distinct MainActor turns. Stop, deletion, or
    /// termination can settle the grant between them, so no caller may report the cached success
    /// without re-proving current token, deletion admission, freeze, and exact reference ownership.
    private func validateCompletedEstablishment(
        _ result: EstablishmentResult,
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        proof: AgentSessionOversightRestorationProof?,
        expectedEndpoints: AddEndpointExpectations,
        preserveOnExpectationMismatch: Bool
    ) async -> EstablishmentResult {
        guard result.outcome.failureMessage == nil, let reference = result.reference else { return result }
        if !expectedEndpoints.isEmpty {
            guard let observerEndpoint = result.observerEndpoint,
                  let targetEndpoint = result.targetEndpoint,
                  expectedEndpoints.matches(observer: observerEndpoint, target: targetEndpoint)
            else {
                if preserveOnExpectationMismatch || result.isAlreadyLinked {
                    return EstablishmentResult(
                        outcome: .failed(.rebinding),
                        preservesDurableIntentOnFailure: true
                    )
                }
                await revoke(reference: reference, settlesDurableIntent: false)
                return EstablishmentResult(outcome: .failed(.rebinding))
            }
        }
        guard await deletionFenceAllowsEstablishment(pair) else {
            await revoke(
                reference: reference,
                reason: .sessionDeleted,
                settlesDurableIntent: false
            )
            return EstablishmentResult(outcome: .failed(.closing))
        }
        if let failure = await retiringOrProofFailure(
            result, pair: pair, proof: proof, reference: reference,
            preserveOnExpectationMismatch: preserveOnExpectationMismatch
        ) { return failure }
        guard await tokenIsCurrent(token) else {
            await revoke(reference: reference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        let registry = AgentSessionDeletionRegistry.shared
        guard !isFrozenForTermination,
              !registry.blocksNewOversight(sessionID: pair.observerSessionID),
              !registry.blocksNewOversight(sessionID: pair.targetSessionID),
              let bookkeeping = bookkeepingByReference[reference],
              bookkeeping.pair == pair,
              bookkeeping.token == token
        else {
            await revoke(
                reference: reference,
                reason: isFrozenForTermination ? .appTerminating : .sessionDeleted,
                settlesDurableIntent: false
            )
            return EstablishmentResult(outcome: .rejected(message: Self.retiredMessage))
        }
        if !expectedEndpoints.isEmpty,
           !liveCandidatesStillMatch(expectedEndpoints, pair: pair)
        {
            if preserveOnExpectationMismatch || result.isAlreadyLinked {
                return EstablishmentResult(
                    outcome: .failed(.rebinding),
                    preservesDurableIntentOnFailure: true
                )
            }
            await revoke(reference: reference, settlesDurableIntent: false)
            return EstablishmentResult(outcome: .failed(.rebinding))
        }
        // No await remains after this check. A readiness regression or retirement fence that
        // landed during the final token/deletion hops cannot be reported as an accepted Add.
        if let failure = await retiringOrProofFailure(
            result, pair: pair, proof: proof, reference: reference,
            preserveOnExpectationMismatch: preserveOnExpectationMismatch
        ) { return failure }
        return result
    }

    private func retiringOrProofFailure(
        _ result: EstablishmentResult,
        pair: AgentSessionOversightIntent,
        proof: AgentSessionOversightRestorationProof?,
        reference: DomainAgentSessionLinkReference,
        preserveOnExpectationMismatch: Bool
    ) async -> EstablishmentResult? {
        guard isRetiringEndpoint(in: pair) || (proof.map { !liveCandidatesStillMatch($0) } ?? false)
        else { return nil }
        let preserve = preserveOnExpectationMismatch || result.isAlreadyLinked
        if !preserve { await revoke(reference: reference, settlesDurableIntent: false) }
        return EstablishmentResult(
            outcome: .failed(.rebinding), preservesDurableIntentOnFailure: preserve
        )
    }

    /// Waits for one exact `(pair, token)` establishment to finish, without starting one.
    func settleEstablishment(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?
    ) async {
        let tasks = establishmentTasks.compactMap { key, task in
            key.pair == pair && key.token == token ? task : nil
        }
        for task in tasks {
            _ = await task.value
        }
    }
}
