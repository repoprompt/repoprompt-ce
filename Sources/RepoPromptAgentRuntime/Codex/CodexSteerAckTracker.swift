import Foundation
import os

/// Correlates MCP-initiated Codex dispatch attempts with their explicit submit path.
///
/// Attempts are independent: dispatch authorization, delivery resolution, timeout, and
/// cancellation are all keyed by attempt ID. Terminal attempts remain tombstoned so a late
/// provider result cannot be buffered for, or accidentally resolve, a newer attempt.
package final class CodexSteerAckTracker: Sendable {
    package static let defaultTimeoutSeconds: TimeInterval = 2.5

    package enum TerminalState: Equatable {
        case steerAccepted
        case startAccepted
        case controlAccepted
        case durablyQueued(queueID: UUID)
        case failed(message: String)
        case cancelled
        case stale(reason: String)
        case timedOut

        package var confirmsInstructionDeliveryOrDurableQueue: Bool {
            switch self {
            case .steerAccepted, .startAccepted, .controlAccepted, .durablyQueued:
                true
            case .failed, .cancelled, .stale, .timedOut:
                false
            }
        }

        package var failureDescriptionForMCP: String? {
            switch self {
            case .steerAccepted, .startAccepted, .controlAccepted, .durablyQueued:
                nil
            case let .failed(message):
                message.isEmpty
                    ? "Codex steer failed before reaching the active run."
                    : message
            case .cancelled:
                "Codex steer was cancelled before it reached the active run."
            case let .stale(reason):
                reason.isEmpty
                    ? "Codex steer was dropped because the active run changed before delivery."
                    : reason
            case .timedOut:
                "Timed out waiting for Codex to acknowledge the steer message. The run may have changed state."
            }
        }
    }

    private struct AttemptRecord {
        var isCancelled = false
        var isDispatchAuthorized = false
        var dispatchContinuation: CheckedContinuation<Bool, Never>?
        var terminalState: TerminalState?
        var terminalContinuation: CheckedContinuation<TerminalState, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private struct State {
        var terminalStateTimeoutSeconds = CodexSteerAckTracker.defaultTimeoutSeconds
        var attempts: [UUID: AttemptRecord] = [:]
        var terminalAttemptOrder: [UUID] = []
        let maxTerminalTombstones = 512
        #if DEBUG
            var test_latestAttemptID: UUID?
        #endif

        mutating func pruneTerminalTombstonesIfNeeded() {
            var index = 0
            while terminalAttemptOrder.count > maxTerminalTombstones, index < terminalAttemptOrder.count {
                let expiredID = terminalAttemptOrder[index]
                if let record = attempts[expiredID],
                   record.terminalState == nil
                   || record.dispatchContinuation != nil
                   || record.terminalContinuation != nil
                {
                    // Keep attempts with live waiters tracked so a later prune can still remove them.
                    index += 1
                    continue
                }
                attempts.removeValue(forKey: expiredID)
                terminalAttemptOrder.remove(at: index)
            }
        }

        mutating func resolveLocked(
            attemptID: UUID,
            state targetState: TerminalState
        ) -> (
            resolvedState: TerminalState,
            timeoutTask: Task<Void, Never>?,
            dispatchContinuation: CheckedContinuation<Bool, Never>?,
            terminalContinuation: CheckedContinuation<TerminalState, Never>?
        )? {
            guard var record = attempts[attemptID],
                  record.terminalState == nil
            else { return nil }
            let resolvedState: TerminalState = record.isCancelled ? .cancelled : targetState
            record.terminalState = resolvedState
            let timeoutTask = record.timeoutTask
            record.timeoutTask = nil
            let dispatchContinuation = record.dispatchContinuation
            record.dispatchContinuation = nil
            let terminalContinuation = record.terminalContinuation
            record.terminalContinuation = nil
            attempts[attemptID] = record
            terminalAttemptOrder.append(attemptID)
            pruneTerminalTombstonesIfNeeded()
            return (resolvedState, timeoutTask, dispatchContinuation, terminalContinuation)
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    #if DEBUG
        package var test_latestAttemptID: UUID? {
            state.withLock(\.test_latestAttemptID)
        }

        package var test_openAttemptIDs: [UUID] {
            state.withLock { state in
                state.attempts.compactMap { attemptID, record in
                    record.terminalState == nil ? attemptID : nil
                }
            }
        }

        @discardableResult
        package func test_cancelOpenAttempts() -> [UUID] {
            let attemptIDs = test_openAttemptIDs
            for attemptID in attemptIDs {
                cancel(attemptID: attemptID)
            }
            return attemptIDs
        }

        package func test_setTerminalStateTimeoutSeconds(_ timeoutSeconds: TimeInterval) {
            state.withLock { $0.terminalStateTimeoutSeconds = timeoutSeconds }
        }
    #endif

    package func beginAttempt() -> UUID {
        let attemptID = UUID()
        state.withLock { state in
            state.attempts[attemptID] = AttemptRecord()
            #if DEBUG
                state.test_latestAttemptID = attemptID
            #endif
        }
        return attemptID
    }

    package func authorizeDispatch(attemptID: UUID) {
        enum Action {
            case none
            case authorize(CheckedContinuation<Bool, Never>?)
            case resolved(
                TerminalState,
                Task<Void, Never>?,
                CheckedContinuation<Bool, Never>?,
                CheckedContinuation<TerminalState, Never>?
            )
        }

        let action = state.withLock { state -> Action in
            guard var record = state.attempts[attemptID],
                  record.terminalState == nil
            else { return .none }
            if record.isCancelled {
                if let settled = state.resolveLocked(attemptID: attemptID, state: .cancelled) {
                    return .resolved(
                        settled.resolvedState,
                        settled.timeoutTask,
                        settled.dispatchContinuation,
                        settled.terminalContinuation
                    )
                }
                return .none
            }
            record.isDispatchAuthorized = true
            let continuation = record.dispatchContinuation
            record.dispatchContinuation = nil
            state.attempts[attemptID] = record
            return .authorize(continuation)
        }

        switch action {
        case .none:
            break
        case let .authorize(continuation):
            continuation?.resume(returning: true)
        case let .resolved(resolvedState, timeoutTask, dispatchContinuation, terminalContinuation):
            timeoutTask?.cancel()
            dispatchContinuation?.resume(returning: false)
            terminalContinuation?.resume(returning: resolvedState)
        }
    }

    package func awaitDispatchAuthorization(attemptID: UUID) async -> Bool {
        let exists = state.withLock { $0.attempts[attemptID] != nil }
        guard exists else { return false }
        if Task.isCancelled {
            cancel(attemptID: attemptID)
            return false
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediateResult = state.withLock { state -> Bool? in
                    guard var record = state.attempts[attemptID],
                          record.terminalState == nil
                    else { return false }
                    if record.isCancelled { return false }
                    if record.isDispatchAuthorized { return true }
                    record.dispatchContinuation = continuation
                    state.attempts[attemptID] = record
                    return nil
                }
                if let immediateResult {
                    continuation.resume(returning: immediateResult)
                }
            }
        } onCancel: { [weak self] in
            self?.cancel(attemptID: attemptID)
        }
    }

    package func resolve(attemptID: UUID, state targetState: TerminalState) {
        let settled = state.withLock { $0.resolveLocked(attemptID: attemptID, state: targetState) }
        guard let settled else { return }
        settled.timeoutTask?.cancel()
        settled.dispatchContinuation?.resume(returning: false)
        settled.terminalContinuation?.resume(returning: settled.resolvedState)
    }

    package func cancel(attemptID: UUID) {
        let settled = state.withLock { state -> (
            resolvedState: TerminalState,
            timeoutTask: Task<Void, Never>?,
            dispatchContinuation: CheckedContinuation<Bool, Never>?,
            terminalContinuation: CheckedContinuation<TerminalState, Never>?
        )? in
            state.attempts[attemptID]?.isCancelled = true
            return state.resolveLocked(attemptID: attemptID, state: .cancelled)
        }
        guard let settled else { return }
        settled.timeoutTask?.cancel()
        settled.dispatchContinuation?.resume(returning: false)
        settled.terminalContinuation?.resume(returning: settled.resolvedState)
    }

    package func markStale(attemptID: UUID, reason: String) {
        resolve(attemptID: attemptID, state: .stale(reason: reason))
    }

    package func awaitTerminalState(
        attemptID: UUID,
        timeoutSeconds: TimeInterval? = nil
    ) async -> TerminalState {
        let exists = state.withLock { $0.attempts[attemptID] != nil }
        guard exists else {
            return .stale(reason: "Codex dispatch attempt was not registered.")
        }
        if Task.isCancelled {
            cancel(attemptID: attemptID)
            return .cancelled
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum Registration {
                    case immediate(TerminalState)
                    case wait(timeout: TimeInterval)
                }

                let registration = state.withLock { state -> Registration in
                    guard var record = state.attempts[attemptID] else {
                        return .immediate(.stale(reason: "Codex dispatch attempt was not registered."))
                    }
                    if let terminalState = record.terminalState {
                        return .immediate(terminalState)
                    }
                    if record.isCancelled {
                        return .immediate(.cancelled)
                    }
                    record.terminalContinuation = continuation
                    state.attempts[attemptID] = record
                    return .wait(timeout: max(0.1, timeoutSeconds ?? state.terminalStateTimeoutSeconds))
                }

                switch registration {
                case let .immediate(terminalState):
                    continuation.resume(returning: terminalState)
                case let .wait(timeout):
                    let timeoutTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        self?.resolve(attemptID: attemptID, state: .timedOut)
                    }
                    let replacedOrShouldCancel = state.withLock { state -> Task<Void, Never>? in
                        guard var record = state.attempts[attemptID],
                              record.terminalState == nil
                        else {
                            return timeoutTask
                        }
                        let previous = record.timeoutTask
                        record.timeoutTask = timeoutTask
                        state.attempts[attemptID] = record
                        return previous
                    }
                    replacedOrShouldCancel?.cancel()
                }
            }
        } onCancel: { [weak self] in
            self?.cancel(attemptID: attemptID)
        }
    }
}
