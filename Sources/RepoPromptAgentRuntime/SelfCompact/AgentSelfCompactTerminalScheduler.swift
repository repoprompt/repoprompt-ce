import Foundation
import RepoPromptDomainRuntime

/// Host contract for `AgentSelfCompactTerminalScheduler`, replacing closure-bag injection
/// with typed protocol dispatch.
@MainActor
package protocol AgentSelfCompactTerminalSchedulerHost: AnyObject {
    func loadSelfCompactState() -> AgentSelfCompactState
    func storeSelfCompactState(_ state: AgentSelfCompactState)
    func isCurrentSelfCompactOwner(_ owner: AgentSelfCompactOwner) -> Bool
    func hasActiveTools(runID: UUID) -> Bool
    func resolveCompactSupport() async -> AgentSessionLinkCompactSupport
    func dispatchNativeCompact(
        requestID: UUID,
        support: AgentSessionLinkCompactSupport,
        stillAdmissible: @escaping AgentDispatchCondition,
        physicalStartIsSafe: @escaping AgentDispatchCondition
    ) async -> Bool
    func now() -> ContinuousClock.Instant
    func sleep(for duration: Duration) async
}

package extension AgentSelfCompactTerminalSchedulerHost {
    func now() -> ContinuousClock.Instant {
        .now
    }

    func sleep(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

/// Owns only the origin turn's terminal boundary and native-command start. Completion and note
/// delivery are deliberately separate stages. A restored attempt never constructs this worker.
@MainActor
package final class AgentSelfCompactTerminalScheduler {
    private let host: any AgentSelfCompactTerminalSchedulerHost
    private let maximumDrainPolls: Int

    package init(
        host: any AgentSelfCompactTerminalSchedulerHost,
        maximumDrainPolls: Int = 600
    ) {
        self.host = host
        self.maximumDrainPolls = maximumDrainPolls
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
        var state = host.loadSelfCompactState()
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
            return Task { [self] in
                await settleRejectedIfUnresolved(requestID: attempt.id, owner: owner)
            }
        case .stale:
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return nil
        case .accepted(successorEpoch: nil):
            break
        case .accepted:
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return nil
        }
        // Only the host's typed, exact-conversation overflow request may use a failed origin.
        let admissibleTerminal = terminalState == .completed
            || (terminalState == .failed && verifiedOverflowOrigin && attempt.claudeOverflowHoldID != nil)
        guard !successorClaimed, admissibleTerminal, host.isCurrentSelfCompactOwner(owner) else {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return nil
        }
        state.active?.phase = .compactDispatchPending
        host.storeSelfCompactState(state)
        // The barrier has finished publication but may still be inside its own stack. A new task is
        // the earliest place provider preparation may begin, and this task owns the bounded drain.
        return Task { [self] in
            await run(requestID: attempt.id, owner: owner, teardownSettled: teardownSettled)
        }
    }

    /// Local input wins only once accepted, not when a draft changes or admission is refused.
    package func cancelForAcceptedLocalInput() {
        var state = host.loadSelfCompactState()
        guard let phase = state.active?.phase,
              phase == .scheduled || phase == .compactDispatchPending
        else { return }
        state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        host.storeSelfCompactState(state)
    }

    private func run(
        requestID: UUID,
        owner: AgentSelfCompactOwner,
        teardownSettled: @escaping @MainActor () -> Bool
    ) async {
        let deadline = host.now().advanced(by: .milliseconds(100 * maximumDrainPolls))
        var polls = 0
        func drain() async -> Bool {
            while true {
                guard isPending(requestID, owner: owner) else { return false }
                guard host.isCurrentSelfCompactOwner(owner) else {
                    settleCancellation(requestID)
                    return false
                }
                guard host.now() < deadline else {
                    settleFailure(requestID)
                    return false
                }
                if teardownSettled(), !host.hasActiveTools(runID: owner.runID) { return true }
                guard polls < maximumDrainPolls else {
                    settleFailure(requestID)
                    return false
                }
                polls += 1
                await host.sleep(for: .milliseconds(100))
                await Task.yield()
            }
        }
        guard await drain() else { return }
        guard isPending(requestID, owner: owner) else { return }
        guard host.isCurrentSelfCompactOwner(owner) else {
            settleCancellation(requestID)
            return
        }
        let admittedSupport = await host.resolveCompactSupport()
        // A new tool can arrive while support suspends. Continue the same bounded drain,
        // rather than granting a second budget or dispatching over it.
        guard await drain() else { return }
        guard isPending(requestID, owner: owner) else { return }
        guard host.isCurrentSelfCompactOwner(owner) else {
            settleCancellation(requestID)
            return
        }
        guard host.loadSelfCompactState().active?.admittedSupport == admittedSupport,
              admittedSupport == .codex || admittedSupport == .claudeCode
              || admittedSupport == .acpAdvertisedCommand
        else {
            settleFailure(requestID)
            return
        }
        var state = host.loadSelfCompactState()
        state.active?.phase = .dispatchingCompact
        state.active?.compactDispatchStarted = true
        host.storeSelfCompactState(state)
        // This separate closure survives the asynchronous runner start without capturing the
        // scheduler (and thus the session) through the session's own provider fence.
        let probeHost = host
        let physicalStartIsSafe: @MainActor () -> Bool = {
            probeHost.now() < deadline && teardownSettled() && !probeHost.hasActiveTools(runID: owner.runID)
        }
        let didStart = await host.dispatchNativeCompact(
            requestID: requestID,
            support: admittedSupport,
            stillAdmissible: { [self] in
                isDispatching(requestID, owner: owner)
                    && host.isCurrentSelfCompactOwner(owner)
                    && host.loadSelfCompactState().active?.admittedSupport == admittedSupport
                    && physicalStartIsSafe()
            },
            physicalStartIsSafe: physicalStartIsSafe
        )
        guard isDispatching(requestID, owner: owner) else { return }
        guard host.isCurrentSelfCompactOwner(owner) else {
            if didStart {
                settleCompletionUnverified(requestID)
            } else {
                settleCancellation(requestID)
            }
            return
        }
        state = host.loadSelfCompactState()
        if didStart {
            state.active?.phase = .awaitingCompactTurn
            host.storeSelfCompactState(state)
        } else {
            settleFailure(requestID)
        }
    }

    private func settleRejectedIfUnresolved(requestID: UUID, owner: AgentSelfCompactOwner) async {
        // A rejected publication gets only a short duplicate-commit retry window, not the full
        // teardown/tool-drain budget.
        for _ in 0 ..< min(maximumDrainPolls, 50) {
            guard let attempt = host.loadSelfCompactState().active,
                  attempt.id == requestID, attempt.owner == owner, attempt.phase == .scheduled
            else { return }
            await host.sleep(for: .milliseconds(100))
            await Task.yield()
        }
        guard let attempt = host.loadSelfCompactState().active,
              attempt.id == requestID, attempt.owner == owner, attempt.phase == .scheduled
        else { return }
        settleFailure(requestID)
    }

    private func isPending(_ requestID: UUID, owner: AgentSelfCompactOwner) -> Bool {
        guard let attempt = host.loadSelfCompactState().active else { return false }
        return attempt.id == requestID && attempt.phase == .compactDispatchPending
            && attempt.owner == owner
    }

    private func isDispatching(_ requestID: UUID, owner: AgentSelfCompactOwner) -> Bool {
        guard let attempt = host.loadSelfCompactState().active else { return false }
        return attempt.id == requestID && attempt.phase == .dispatchingCompact
            && attempt.owner == owner
    }

    private func settleCancellation(_ requestID: UUID) {
        var state = host.loadSelfCompactState()
        guard state.active?.id == requestID else { return }
        state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        host.storeSelfCompactState(state)
    }

    private func settleCompletionUnverified(_ requestID: UUID) {
        var state = host.loadSelfCompactState()
        guard state.active?.id == requestID else { return }
        state.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
        host.storeSelfCompactState(state)
    }

    private func settleFailure(_ requestID: UUID) {
        var state = host.loadSelfCompactState()
        guard state.active?.id == requestID else { return }
        state.settle(.failed, noteDelivery: .notSent, completionVerified: false)
        host.storeSelfCompactState(state)
    }
}
