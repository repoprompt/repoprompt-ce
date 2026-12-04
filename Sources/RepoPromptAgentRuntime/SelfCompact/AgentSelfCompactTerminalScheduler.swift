import Foundation
import RepoPromptDomainRuntime

/// Owns only the origin turn's terminal boundary and native-command start. Completion and note
/// delivery are deliberately separate stages. A restored attempt never constructs this worker.
@MainActor
package final class AgentSelfCompactTerminalScheduler {
    package typealias Dispatch = @MainActor (
        _ requestID: UUID,
        _ support: AgentSessionLinkCompactSupport,
        _ stillAdmissible: @escaping @MainActor () -> Bool,
        _ physicalStartIsSafe: @escaping @MainActor () -> Bool
    ) async -> Bool

    private let load: @MainActor () -> AgentSelfCompactState
    private let store: @MainActor (AgentSelfCompactState) -> Void
    private let isCurrentOwner: @MainActor (AgentSelfCompactOwner) -> Bool
    private let hasActiveTools: @MainActor (UUID) -> Bool
    private let support: @MainActor () async -> AgentSessionLinkCompactSupport
    private let dispatch: Dispatch
    private let sleep: @MainActor (Duration) async -> Void
    private let maximumDrainPolls: Int
    private let now: @MainActor () -> ContinuousClock.Instant

    package init(
        load: @escaping @MainActor () -> AgentSelfCompactState,
        store: @escaping @MainActor (AgentSelfCompactState) -> Void,
        isCurrentOwner: @escaping @MainActor (AgentSelfCompactOwner) -> Bool,
        hasActiveTools: @escaping @MainActor (UUID) -> Bool,
        support: @escaping @MainActor () async -> AgentSessionLinkCompactSupport,
        dispatch: @escaping Dispatch,
        maximumDrainPolls: Int = 600,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @MainActor (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        }
    ) {
        self.load = load
        self.store = store
        self.isCurrentOwner = isCurrentOwner
        self.hasActiveTools = hasActiveTools
        self.support = support
        self.dispatch = dispatch
        self.maximumDrainPolls = maximumDrainPolls
        self.now = now
        self.sleep = sleep
    }

    /// Called only after publication and successor arbitration. It never contacts a provider inline.
    /// Returns the worker launched by this notification, not the compact turn's completion.
    @discardableResult
    package func terminalSettled(
        runID: UUID?,
        runAttemptID: UUID,
        terminalState: AgentSessionRunState,
        publication: AgentRunTerminalPublicationResult,
        successorClaimed: Bool,
        verifiedOverflowOrigin: Bool = false,
        teardownSettled: @escaping @MainActor () -> Bool
    ) -> Task<Void, Never>? {
        var state = load()
        guard let attempt = state.active,
              attempt.phase == .scheduled,
              let owner = attempt.owner,
              owner.runID == runID,
              owner.runAttemptID == runAttemptID
        else { return nil }

        switch publication {
        case .rejected:
            // A duplicate commit may retry this exact revision, but an unretired rejection must
            // not block readiness forever if no retry comes.
            return Task { @MainActor [self] in
                await settleRejectedIfUnresolved(requestID: attempt.id, owner: owner)
            }
        case .stale:
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            store(state)
            return nil
        case .accepted(successorEpoch: nil):
            break
        case .accepted:
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            store(state)
            return nil
        }
        // Only the host's typed, exact-conversation overflow request may use a failed origin.
        let admissibleTerminal = terminalState == .completed
            || (terminalState == .failed && verifiedOverflowOrigin && attempt.claudeOverflowHoldID != nil)
        guard !successorClaimed, admissibleTerminal, isCurrentOwner(owner) else {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            store(state)
            return nil
        }
        state.active?.phase = .compactDispatchPending
        store(state)
        // The barrier has finished publication but may still be inside its own stack. A new task is
        // the earliest place provider preparation may begin, and this task owns the bounded drain.
        return Task { @MainActor [self] in
            await run(requestID: attempt.id, owner: owner, teardownSettled: teardownSettled)
        }
    }

    /// Local input wins only once accepted, not when a draft changes or admission is refused.
    package func cancelForAcceptedLocalInput() {
        var state = load()
        guard let phase = state.active?.phase,
              phase == .scheduled || phase == .compactDispatchPending
        else { return }
        state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        store(state)
    }

    private func run(
        requestID: UUID,
        owner: AgentSelfCompactOwner,
        teardownSettled: @escaping @MainActor () -> Bool
    ) async {
        let deadline = now().advanced(by: .milliseconds(100 * maximumDrainPolls))
        var polls = 0
        func drain() async -> Bool {
            while true {
                guard isPending(requestID, owner: owner) else { return false }
                guard isCurrentOwner(owner) else {
                    settleCancellation(requestID)
                    return false
                }
                guard now() < deadline else {
                    settleFailure(requestID)
                    return false
                }
                if teardownSettled(), !hasActiveTools(owner.runID) { return true }
                guard polls < maximumDrainPolls else {
                    settleFailure(requestID)
                    return false
                }
                polls += 1
                await sleep(.milliseconds(100))
                await Task.yield()
            }
        }
        guard await drain() else { return }
        guard isPending(requestID, owner: owner) else { return }
        guard isCurrentOwner(owner) else {
            settleCancellation(requestID)
            return
        }
        let admittedSupport = await support()
        // A new tool can arrive while support suspends. Continue the same bounded drain,
        // rather than granting a second budget or dispatching over it.
        guard await drain() else { return }
        guard isPending(requestID, owner: owner) else { return }
        guard isCurrentOwner(owner) else {
            settleCancellation(requestID)
            return
        }
        guard load().active?.admittedSupport == admittedSupport,
              admittedSupport == .codex || admittedSupport == .claudeCode
              || admittedSupport == .acpAdvertisedCommand
        else {
            settleFailure(requestID)
            return
        }
        var state = load()
        state.active?.phase = .dispatchingCompact
        state.active?.compactDispatchStarted = true
        store(state)
        // This separate closure survives the asynchronous runner start without capturing the
        // scheduler (and thus the session) through the session's own provider fence.
        let toolsAreActive = hasActiveTools
        let clockNow = now
        let physicalStartIsSafe: @MainActor () -> Bool = {
            clockNow() < deadline && teardownSettled() && !toolsAreActive(owner.runID)
        }
        let didStart = await dispatch(requestID, admittedSupport, { [self] in
            isDispatching(requestID, owner: owner)
                && isCurrentOwner(owner)
                && load().active?.admittedSupport == admittedSupport
                && physicalStartIsSafe()
        }, physicalStartIsSafe)
        guard isDispatching(requestID, owner: owner) else { return }
        guard isCurrentOwner(owner) else {
            if didStart {
                settleCompletionUnverified(requestID)
            } else {
                settleCancellation(requestID)
            }
            return
        }
        state = load()
        if didStart {
            state.active?.phase = .awaitingCompactTurn
            store(state)
        } else {
            settleFailure(requestID)
        }
    }

    private func settleRejectedIfUnresolved(requestID: UUID, owner: AgentSelfCompactOwner) async {
        // A rejected publication gets only a short duplicate-commit retry window, not the full
        // teardown/tool-drain budget.
        for _ in 0 ..< min(maximumDrainPolls, 50) {
            guard let attempt = load().active,
                  attempt.id == requestID, attempt.owner == owner, attempt.phase == .scheduled
            else { return }
            await sleep(.milliseconds(100))
            await Task.yield()
        }
        guard let attempt = load().active,
              attempt.id == requestID, attempt.owner == owner, attempt.phase == .scheduled
        else { return }
        settleFailure(requestID)
    }

    private func isPending(_ requestID: UUID, owner: AgentSelfCompactOwner) -> Bool {
        guard let attempt = load().active else { return false }
        return attempt.id == requestID && attempt.phase == .compactDispatchPending
            && attempt.owner == owner
    }

    private func isDispatching(_ requestID: UUID, owner: AgentSelfCompactOwner) -> Bool {
        guard let attempt = load().active else { return false }
        return attempt.id == requestID && attempt.phase == .dispatchingCompact
            && attempt.owner == owner
    }

    private func settleCancellation(_ requestID: UUID) {
        var state = load()
        guard state.active?.id == requestID else { return }
        state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        store(state)
    }

    private func settleCompletionUnverified(_ requestID: UUID) {
        var state = load()
        guard state.active?.id == requestID else { return }
        state.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
        store(state)
    }

    private func settleFailure(_ requestID: UUID) {
        var state = load()
        guard state.active?.id == requestID else { return }
        state.settle(.failed, noteDelivery: .notSent, completionVerified: false)
        store(state)
    }
}
