import Foundation

/// Host contract for `AgentSelfCompactNativeCompletionCoordinator`, replacing closure-bag
/// injection with typed protocol dispatch.
@MainActor
package protocol AgentSelfCompactNativeCompletionHost: AnyObject {
    func loadSelfCompactState() -> AgentSelfCompactState
    func storeSelfCompactState(_ state: AgentSelfCompactState)
    func isCurrentSelfCompactOwner(_ owner: AgentSelfCompactOwner) -> Bool
    func dispatchSelfCompactNote(
        requestID: UUID,
        stillAdmissible: @escaping AgentDispatchCondition
    ) async -> Bool
    func verifyOverflowCompletion(_ attempt: AgentSelfCompactAttempt) -> Bool
    func selfCompactProducerStarted(requestID: UUID, task: Task<Void, Never>)
    func now() -> ContinuousClock.Instant
    func sleep(for duration: Duration) async
}

package extension AgentSelfCompactNativeCompletionHost {
    func verifyOverflowCompletion(_: AgentSelfCompactAttempt) -> Bool {
        false
    }

    func selfCompactProducerStarted(requestID _: UUID, task _: Task<Void, Never>) {}

    func now() -> ContinuousClock.Instant {
        .now
    }

    func sleep(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

/// Request-correlated native completion and one-shot continuation. The injectable clock makes
/// the 300-second native deadline and the 90-second ACP settle testable without wall-clock waits.
/// Expiry parks the note without sending it; a later same-request confirmation may resume it.
///
/// ACP completion is best-effort. A completed command turn, however long it took, is not verified
/// compaction. Only a vouched context drop is, and a settle timeout parks the note instead of
/// sending one.
@MainActor
package final class AgentSelfCompactNativeCompletionCoordinator {
    package typealias State = AgentSelfCompactState

    private let host: any AgentSelfCompactNativeCompletionHost
    private var deadlineTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var noteTask: Task<Void, Never>?
    private var compactBoundAt: [UUID: ContinuousClock.Instant] = [:]
    private var runtimeCancelled = false
    private var acpTeardownSettled: (@MainActor () -> Bool)?

    package init(host: any AgentSelfCompactNativeCompletionHost) {
        self.host = host
    }

    @discardableResult
    package func bindCompact(
        _ dispatchID: AgentSelfCompactionDispatchID,
        runID: UUID?,
        runAttemptID: UUID?
    ) -> Bool {
        guard !runtimeCancelled else { return false }
        var state = host.loadSelfCompactState()
        guard state.bindCompactRun(dispatchID, runID: runID, attemptID: runAttemptID) else { return false }
        host.storeSelfCompactState(state)
        compactBoundAt[dispatchID.requestID] = host.now()
        deadlineTask?.cancel()
        holdTask?.cancel()
        holdTask = nil
        deadlineTask = Task { [self] in
            await host.sleep(for: .seconds(300))
            guard !Task.isCancelled else { return }
            var current = host.loadSelfCompactState()
            guard current.active?.id == dispatchID.requestID,
                  current.active?.phase == .dispatchingCompact
                  || current.active?.phase == .awaitingCompactTurn
            else { return }
            if let owner = current.active?.owner, !host.isCurrentSelfCompactOwner(owner) {
                current.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            } else if current.active?.claudeOverflowHoldID != nil {
                current.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
            } else {
                // Release the hold without revoking this live request's correlated completion.
                // A late confirmation can still send its undelivered note; ordinary input may
                // consume it first instead.
                current.active?.acpCompletionUnverified = true
                current.active?.phase = .parked
            }
            host.storeSelfCompactState(current)
        }
        if let deadlineTask { host.selfCompactProducerStarted(requestID: dispatchID.requestID, task: deadlineTask) }
        return true
    }

    /// The ACP row baseline is consumed only for this accepted command turn. An unrelated,
    /// duplicate, or rejected publication must leave it available for the real terminal.
    package func acceptsCompactTerminal(
        _ revision: AgentRunTerminalCommitRevision,
        publication: AgentRunTerminalPublicationResult
    ) -> Bool {
        guard let attempt = host.loadSelfCompactState().active,
              attempt.admittedSupport == .acpAdvertisedCommand,
              acceptsCompactConfirmation(attempt),
              attempt.compactRunID == revision.expectedRunID,
              attempt.compactRunAttemptID == revision.ownership.attemptID,
              case .accepted(successorEpoch: nil) = publication
        else { return false }
        return true
    }

    package func compactTurnSettled(
        revision: AgentRunTerminalCommitRevision,
        publication: AgentRunTerminalPublicationResult,
        teardownSettled: @escaping @MainActor () -> Bool,
        assistantOrToolRowCount: Int? = nil,
        vouchedTokenCount: Int? = nil
    ) {
        var state = host.loadSelfCompactState()
        guard let attempt = state.active,
              acceptsCompactConfirmation(attempt),
              let owner = attempt.owner,
              attempt.compactRunID == revision.expectedRunID,
              attempt.compactRunAttemptID == revision.ownership.attemptID
        else { return }
        // Late admission must not turn a retained carry into recovery on a non-confirmation.
        // Lost ownership is different: the old incarnation must never carry or resume the note.
        if attempt.phase == .parked, !host.isCurrentSelfCompactOwner(owner) {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return
        }
        guard case .accepted(successorEpoch: nil) = publication else {
            if case .rejected = publication { return }
            deadlineTask?.cancel()
            if attempt.phase == .parked {
                revokeLateConfirmation(requestID: attempt.id)
                return
            }
            state.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return
        }
        deadlineTask?.cancel()
        guard host.isCurrentSelfCompactOwner(owner) else {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return
        }
        guard revision.successorKind == nil else {
            revokeLateConfirmation(requestID: attempt.id)
            if attempt.claudeOverflowHoldID != nil {
                state.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
            } else {
                state.active?.phase = .parked
            }
            host.storeSelfCompactState(state)
            return
        }
        if attempt.claudeOverflowHoldID != nil {
            if revision.terminalState != .completed || attempt.claudePostCompactTokens == nil {
                state.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
                host.storeSelfCompactState(state)
                return
            }
            state.active?.phase = .awaitingNoteBoundary
            host.storeSelfCompactState(state)
            noteTask = Task { [self] in
                await settleOverflow(attempt, owner: owner, teardownSettled: teardownSettled)
            }
            if let noteTask {
                host.selfCompactProducerStarted(requestID: attempt.id, task: noteTask)
            }
            return
        }
        if attempt.admittedSupport == .acpAdvertisedCommand {
            classifyACPCommandTurn(
                requestID: attempt.id,
                owner: owner,
                terminalCompleted: revision.terminalState == .completed,
                assistantOrToolRowCount: assistantOrToolRowCount,
                vouchedTokenCount: vouchedTokenCount,
                teardownSettled: teardownSettled
            )
            return
        }
        let succeeded = revision.terminalState == .completed
            && (attempt.admittedSupport == .claudeCode || attempt.compactTurnSucceeded == true)
        guard succeeded else {
            if attempt.phase == .parked {
                revokeLateConfirmation(requestID: attempt.id)
                return
            }
            state.settle(.failed, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return
        }
        state.active?.acpCompletionUnverified = nil
        state.active?.compactTurnSucceeded = true
        state.active?.phase = .awaitingNoteBoundary
        host.storeSelfCompactState(state)
        noteTask = Task { [self] in
            await beginNote(requestID: attempt.id, owner: owner, teardownSettled: teardownSettled)
        }
        if let noteTask {
            host.selfCompactProducerStarted(requestID: attempt.id, task: noteTask)
        }
    }

    private func settleOverflow(
        _ attempt: AgentSelfCompactAttempt, owner: AgentSelfCompactOwner,
        teardownSettled: @escaping @MainActor () -> Bool
    ) async {
        let deadline = host.now().advanced(by: .seconds(60))
        while !Task.isCancelled {
            var state = host.loadSelfCompactState()
            guard state.active?.id == attempt.id, state.active?.phase == .awaitingNoteBoundary else { return }
            if host.isCurrentSelfCompactOwner(owner), host.now() < deadline, !teardownSettled() {
                await host.sleep(for: .milliseconds(100))
                await Task.yield()
                continue
            }
            let verified = host.isCurrentSelfCompactOwner(owner) && host.now() < deadline && host.verifyOverflowCompletion(attempt)
            state.settle(verified ? .compacted : .completionUnverified, noteDelivery: .notSent, completionVerified: verified)
            host.storeSelfCompactState(state)
            return
        }
    }

    /// A writer can bind after the note pipeline starts but before its physical send. Release the
    /// hold only while the note is provably unattempted; an attempted send remains ambiguous.
    @discardableResult
    package func cancelUnattemptedNoteIfOwnerLost(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        var state = host.loadSelfCompactState()
        guard dispatchID.stage == .note,
              let attempt = state.active,
              attempt.id == dispatchID.requestID,
              attempt.phase == .noteDispatchPending || attempt.phase == .dispatchingNote || attempt.phase == .parked,
              !attempt.noteDispatchStarted,
              let owner = attempt.owner,
              !host.isCurrentSelfCompactOwner(owner)
        else { return false }
        noteTask?.cancel()
        state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        host.storeSelfCompactState(state)
        return true
    }

    package func cancelRuntimeWork() {
        runtimeCancelled = true
        compactBoundAt.removeAll()
        deadlineTask?.cancel()
        deadlineTask = nil
        holdTask?.cancel()
        holdTask = nil
        noteTask?.cancel()
        noteTask = nil
        acpTeardownSettled = nil
    }

    /// A usage report naturally reaching this live ACP request may verify its undelivered note
    /// during or after the settle hold. Equal, higher, and unknown counts cannot verify completion.
    package func noteVouchedContextCount(_ tokens: Int?) {
        let state = host.loadSelfCompactState()
        guard !runtimeCancelled,
              let attempt = state.active,
              attempt.admittedSupport == .acpAdvertisedCommand,
              attempt.phase == .acpSettling || acceptsCompactConfirmation(attempt),
              let owner = attempt.owner,
              let teardown = acpTeardownSettled,
              AgentSelfCompactInstantReturn.isVouchedDrop(
                  before: state.active?.usedTokensBeforeCompact,
                  current: tokens
              )
        else { return }
        beginVerifiedACPNote(requestID: attempt.id, owner: owner, teardownSettled: teardown)
    }

    /// An ordinary accepted input may win after native dispatch. It carries the parked note on
    /// its own physical send; the maintenance worker never races it with an extra prompt.
    package func supersedeForOrdinaryInput() {
        holdTask?.cancel()
        holdTask = nil
        acpTeardownSettled = nil
        var state = host.loadSelfCompactState()
        if let requestID = state.active?.id { compactBoundAt.removeValue(forKey: requestID) }
        guard let attempt = state.active,
              attempt.phase != .scheduled,
              attempt.phase != .compactDispatchPending,
              attempt.phase != .parked,
              !attempt.noteDispatchStarted
        else { return }
        deadlineTask?.cancel()
        if let owner = attempt.owner, !host.isCurrentSelfCompactOwner(owner) {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
        } else if attempt.claudeOverflowHoldID != nil {
            state.settle(.completionUnverified, noteDelivery: .notSent, completionVerified: false)
        } else {
            state.active?.phase = .parked
        }
        host.storeSelfCompactState(state)
    }

    private func classifyACPCommandTurn(
        requestID: UUID,
        owner: AgentSelfCompactOwner,
        terminalCompleted: Bool,
        assistantOrToolRowCount: Int?,
        vouchedTokenCount: Int?,
        teardownSettled: @escaping @MainActor () -> Bool
    ) {
        guard terminalCompleted else {
            var state = host.loadSelfCompactState()
            guard state.active?.id == requestID else { return }
            if state.active?.phase == .parked {
                revokeLateConfirmation(requestID: requestID)
                return
            }
            state.settle(.failed, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return
        }
        acpTeardownSettled = teardownSettled
        let before = host.loadSelfCompactState().active?.usedTokensBeforeCompact
        if AgentSelfCompactInstantReturn.isVouchedDrop(before: before, current: vouchedTokenCount) {
            beginVerifiedACPNote(requestID: requestID, owner: owner, teardownSettled: teardownSettled)
            return
        }
        let instant = AgentSelfCompactInstantReturn.isInstantReturn(
            elapsed: elapsedSinceCompactBind(requestID),
            assistantOrToolRowCount: assistantOrToolRowCount
        )
        guard instant else {
            parkACPUnverified(requestID)
            return
        }
        var state = host.loadSelfCompactState()
        guard state.active?.id == requestID,
              state.active?.phase == .dispatchingCompact || state.active?.phase == .awaitingCompactTurn
        else { return }
        state.active?.phase = .acpSettling
        host.storeSelfCompactState(state)
        holdTask?.cancel()
        holdTask = Task { [self] in
            await host.sleep(for: AgentSelfCompactInstantReturn.settleDuration)
            guard !Task.isCancelled else { return }
            parkACPUnverified(requestID)
        }
        if let holdTask { host.selfCompactProducerStarted(requestID: requestID, task: holdTask) }
    }

    private func beginVerifiedACPNote(
        requestID: UUID,
        owner: AgentSelfCompactOwner,
        teardownSettled: @escaping @MainActor () -> Bool
    ) {
        holdTask?.cancel()
        holdTask = nil
        acpTeardownSettled = nil
        var state = host.loadSelfCompactState()
        guard !runtimeCancelled, let attempt = state.active, attempt.id == requestID,
              attempt.phase == .acpSettling || acceptsCompactConfirmation(attempt)
        else { return }
        guard host.isCurrentSelfCompactOwner(owner) else {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            host.storeSelfCompactState(state)
            return
        }
        state.active?.acpCompletionUnverified = nil
        state.active?.compactTurnSucceeded = true
        state.active?.phase = .awaitingNoteBoundary
        host.storeSelfCompactState(state)
        noteTask?.cancel()
        noteTask = Task { [self] in
            await beginNote(requestID: requestID, owner: owner, teardownSettled: teardownSettled)
        }
        if let noteTask { host.selfCompactProducerStarted(requestID: requestID, task: noteTask) }
    }

    private func parkACPUnverified(_ requestID: UUID) {
        var state = host.loadSelfCompactState()
        guard state.active?.id == requestID, state.active?.noteDispatchStarted != true else { return }
        switch state.active?.phase {
        case .acpSettling, .awaitingCompactTurn, .dispatchingCompact:
            break
        default:
            return
        }
        state.active?.acpCompletionUnverified = true
        state.active?.phase = .parked
        host.storeSelfCompactState(state)
    }

    /// Keep the parked one-shot carry, but stop both terminal and natural ACP-vouch resumption.
    private func revokeLateConfirmation(requestID: UUID) {
        compactBoundAt.removeValue(forKey: requestID)
        acpTeardownSettled = nil
    }

    private func acceptsCompactConfirmation(_ attempt: AgentSelfCompactAttempt) -> Bool {
        !runtimeCancelled && attempt.canAcceptCompactConfirmation
            && (attempt.phase != .parked || compactBoundAt[attempt.id] != nil)
    }

    private func elapsedSinceCompactBind(_ requestID: UUID) -> Duration? {
        guard let start = compactBoundAt[requestID] else { return nil }
        return start.duration(to: host.now())
    }

    private func beginNote(
        requestID: UUID,
        owner: AgentSelfCompactOwner,
        teardownSettled: @escaping @MainActor () -> Bool
    ) async {
        for _ in 0 ..< 600 {
            guard !runtimeCancelled, host.loadSelfCompactState().active?.id == requestID,
                  host.loadSelfCompactState().active?.phase == .awaitingNoteBoundary
            else { return }
            guard host.isCurrentSelfCompactOwner(owner) else {
                var state = host.loadSelfCompactState()
                state.settle(.cancelled, noteDelivery: .notSent, completionVerified: true)
                host.storeSelfCompactState(state)
                return
            }
            if teardownSettled() { break }
            await host.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            await Task.yield()
        }
        var state = host.loadSelfCompactState()
        guard !runtimeCancelled, state.active?.id == requestID,
              state.active?.phase == .awaitingNoteBoundary
        else { return }
        guard host.isCurrentSelfCompactOwner(owner) else {
            state.settle(.cancelled, noteDelivery: .notSent, completionVerified: true)
            host.storeSelfCompactState(state)
            return
        }
        guard teardownSettled() else {
            state.active?.phase = .parked
            host.storeSelfCompactState(state)
            return
        }
        state.active?.phase = .noteDispatchPending
        host.storeSelfCompactState(state)
        let didStart = await host.dispatchSelfCompactNote(requestID: requestID) { [self] in
            let current = host.loadSelfCompactState().active
            return !runtimeCancelled && current?.id == requestID
                && (current?.phase == .noteDispatchPending || current?.phase == .dispatchingNote)
                && current?.noteDispatchStarted == false
                && host.isCurrentSelfCompactOwner(owner)
        }
        state = host.loadSelfCompactState()
        guard !runtimeCancelled, state.active?.id == requestID else { return }
        if !didStart, state.active?.noteDispatchStarted == false {
            if !host.isCurrentSelfCompactOwner(owner) {
                state.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            } else {
                state.active?.phase = .parked
            }
            host.storeSelfCompactState(state)
        }
    }
}
