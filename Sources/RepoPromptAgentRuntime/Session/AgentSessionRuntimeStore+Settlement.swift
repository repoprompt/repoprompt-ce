import Foundation

package extension AgentSessionRuntimeStore.Scope {
    /// Subscribe before checking settlement. Buffered invalidations cannot be lost between a
    /// producer finalizer and the next await. This is scope-local, not link candidate readiness.
    func observeSettlement() -> (UUID, AsyncStream<Void>) {
        let id = UUID()
        let stream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            settlementObservers[id] = continuation
        }
        return (id, stream)
    }

    func removeSettlementObserver(_ id: UUID) {
        settlementObservers.removeValue(forKey: id)?.finish()
    }

    func noteSettlementChanged() {
        for observer in settlementObservers.values {
            observer.yield(())
        }
        if appDelegate?.shouldCheckDetachedFinalSaveFailureOnSettlement() == true {
            persistence.retainDetachedFinalSaveFailureIfReady()
        }
    }

    /// Synchronous MainActor half of settlement. Provider actor/domain-registration probes stay
    /// with the prepared owner and must be revalidated across their awaits. This query creates
    /// no admission or save receipt; a clean payload is meaningful only after its owner's save.
    struct Settlement: Equatable {
        package enum Blocker: Hashable {
            case notInstalled, run, pendingStart, provider, effects, durability, worktree, terminalTeardown, drainCapability
        }

        package let blockers: Set<Blocker>
        // Phase-0 compatibility projection retained while `releaseWriterClaimsAfterDrain()`
        // still owns legacy retirement; retire once all test fixtures use host-owned drains.
        package var legacyDrainCanRelease = false
        package var isSettled: Bool {
            blockers.isEmpty
        }

        /// Existing handoff preparation may join effects and flush a dirty payload. Neither is
        /// permission to hand off: the final synchronous check must require `isSettled`.
        package var isQuiescent: Bool {
            blockers.subtracting([.effects, .durability]).isEmpty
        }

        /// Teardown has its own existing join, not a readiness signal. A host may join it
        /// once run/attempt publication is complete, but must still require full settlement.
        package var canJoinHostDrain: Bool {
            blockers.subtracting([.effects, .durability, .terminalTeardown]).isEmpty
        }

        package init(blockers: Set<Blocker>, legacyDrainCanRelease: Bool = false) {
            self.blockers = blockers
            self.legacyDrainCanRelease = legacyDrainCanRelease
        }
    }

    func settlement(for session: AgentTabSession) -> Settlement {
        guard sessions[session.tabID] === session else { return .init(blockers: [.notInstalled]) }
        var blockers: Set<Settlement.Blocker> = []
        if session.runState.isActive || session.terminalCommitInProgress || session.activeRunOwnership != nil
            || session.activeRunLiveness != nil || session.pendingSupersedingTurnCompletions != 0
        {
            blockers.insert(.run)
        }
        if session.lastTerminalCommitRevision != nil, appDelegate?.providerSwitchTerminalIsSettled(for: session) != true {
            blockers.insert(.terminalTeardown)
        }
        if session.isComposerSubmissionInFlight || continuation.hasPendingStarts(for: session)
            || session.hasPendingDirectSends || session.mcpFollowUpRunPending || session.scheduledACPFollowUp != nil
            || !session.pendingInstructions.isEmpty || session.selfCompactAdmissionPendingID != nil
            || session.bindingTransitionInProgress || session.isPreparingInitialWorktree || session.isChangingExecutionLocation
            || session.oversight.pendingAutoWake != nil
        {
            blockers.insert(.pendingStart)
        }
        if session.codexPendingTurnKind != nil || session.codexFallbackDispatchInFlight != nil
            || session.codexFallbackPumpTask != nil || !session.codexFallbackQueue.isEmpty
            || !session.pendingClaudeSteeringInstructions.isEmpty || !session.pendingACPSteeringInstructions.isEmpty
            || session.claudeSteeringFlushTask != nil || session.acpSteeringFlushTask != nil
            || !session.codexNativeToolLiveness.inFlight.isEmpty || session.isSettlingACPBackgroundCompaction
            || session.hasBindingBlockingInteraction
        {
            blockers.insert(.provider)
        }
        // An accepted group outlives its initiating request. Natural handoff must
        // keep its writer and settings lease until the registry joins the worker.
        if let owner = session.oracleBackgroundOwner, OracleBackgroundInvocationRegistry.shared.hasLiveOwner(owner) {
            blockers.insert(.provider)
        }
        let identity = ObjectIdentifier(session)
        if appDelegate?.hasBlockingContextBuilderRun(forSessionIdentity: identity) == true { blockers.insert(.provider) }
        if appDelegate?.hasPendingWorktreeTransitions() == true { blockers.insert(.worktree) }
        if session.activeAgentSessionID.map({ saveQueue.inFlightSessionIDs.contains($0) }) == true
            || appDelegate?.hasPendingAttachmentRetention(for: session) == true
            || appDelegate?.hasPendingInteractionEffects(for: session) == true
            || appDelegate?.hasPendingLinkEffects(forSessionIdentity: identity) == true
            || messageDelivery.hasPending(for: identity)
        {
            blockers.insert(.effects)
        }
        if let retainedDrain { blockers.formUnion(retainedDrain.effectBlockers(for: session)) }
        let deleted = session.activeAgentSessionID.map {
            store.deletionStatus($0) == .deleted
        } == true
        if session.isDirty, !deleted { blockers.insert(.durability) }
        return .init(
            blockers: blockers,
            legacyDrainCanRelease: !session.runState.isActive && !session.isComposerSubmissionInFlight && !session.hasPendingDirectSends
                && !session.terminalCommitInProgress && (!session.isDirty || deleted)
        )
    }
}

package extension AgentSessionRuntimeStore.Scope {
    /// The producer retains the exact session and scope while the headless delivery owner
    /// tracks its join, even when the session is no longer in the live map.
    @discardableResult
    func retainMessageEffect<Outcome: Sendable>(
        for session: AgentTabSession, operation: @escaping @MainActor () async -> Outcome
    ) -> Task<Outcome, Never> {
        messageDelivery.retain(for: ObjectIdentifier(session), onSettled: { [self, session] in
            noteSettlementChanged()
            withExtendedLifetime(session) {}
        }, operation: operation)
    }
}
