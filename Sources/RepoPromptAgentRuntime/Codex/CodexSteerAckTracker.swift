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

    private enum Dispatch {
        case pending
        case waiting(CheckedContinuation<Bool, Never>)
        case authorized
        case claimed
    }

    private struct AttemptRecord {
        var dispatch = Dispatch.pending
        var observers: [CheckedContinuation<TerminalState, Never>] = []
    }

    private struct State {
        var terminalStateTimeoutSeconds = CodexSteerAckTracker.defaultTimeoutSeconds
        var attempts: [UUID: AttemptRecord] = [:]
        var results: [UUID: TerminalState] = [:]
        var terminalAttemptOrder: [UUID] = []

        #if DEBUG
            var test_latestAttemptID: UUID?
        #endif

        mutating func settle(_ id: UUID, result: TerminalState) -> AttemptRecord? {
            guard let record = attempts.removeValue(forKey: id) else { return nil }
            results[id] = result
            terminalAttemptOrder.append(id)
            if terminalAttemptOrder.count > 512 {
                results.removeValue(forKey: terminalAttemptOrder.removeFirst())
            }
            return record
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    #if DEBUG
        package var test_latestAttemptID: UUID? {
            state.withLock(\.test_latestAttemptID)
        }

        package var test_openAttemptIDs: [UUID] {
            state.withLock { Array($0.attempts.keys) }
        }

        func test_observerCount(attemptID: UUID) -> Int {
            state.withLock { $0.attempts[attemptID]?.observers.count ?? 0 }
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
        let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard let record = state.attempts[attemptID] else { return nil }
            switch record.dispatch {
            case .pending:
                state.attempts[attemptID]?.dispatch = .authorized
                return nil
            case let .waiting(waiter):
                state.attempts[attemptID]?.dispatch = .claimed
                return waiter
            case .authorized, .claimed:
                return nil
            }
        }
        waiter?.resume(returning: true)
    }

    /// Each attempt admits a single producer. Observers share its terminal receipt.
    package func awaitDispatchAuthorization(attemptID: UUID) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate = state.withLock { state -> Bool? in
                    guard let record = state.attempts[attemptID] else { return false }
                    switch record.dispatch {
                    case .pending:
                        state.attempts[attemptID]?.dispatch = .waiting(continuation)
                        return nil
                    case .authorized:
                        state.attempts[attemptID]?.dispatch = .claimed
                        return true
                    case .waiting, .claimed:
                        return false
                    }
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            self.cancel(attemptID: attemptID)
        }
    }

    /// Authorization may have expired while this producer waited for the serial gate.
    package func canDispatch(attemptID: UUID) -> Bool {
        state.withLock {
            if case .claimed? = $0.attempts[attemptID]?.dispatch { return true }
            return false
        }
    }

    package func resolve(attemptID: UUID, state targetState: TerminalState) {
        guard let record = state.withLock({ $0.settle(attemptID, result: targetState) }) else { return }
        if case let .waiting(waiter) = record.dispatch {
            waiter.resume(returning: false)
        }
        for observer in record.observers {
            observer.resume(returning: targetState)
        }
    }

    package func cancel(attemptID: UUID) {
        resolve(attemptID: attemptID, state: .cancelled)
    }

    package func markStale(attemptID: UUID, reason: String) {
        resolve(attemptID: attemptID, state: .stale(reason: reason))
    }

    package func awaitTerminalState(
        attemptID: UUID,
        timeoutSeconds: TimeInterval? = nil
    ) async -> TerminalState {
        await withTaskCancellationHandler {
            if let result = state.withLock({ $0.results[attemptID] }) { return result }
            let seconds = timeoutSeconds ?? state.withLock(\.terminalStateTimeoutSeconds)
            let timeout = Task { [weak self] in
                let bounded = min(max(0.1, seconds), Double(UInt64.max / 1_000_000_000))
                try? await Task.sleep(for: .seconds(bounded))
                guard !Task.isCancelled else { return }
                self?.resolve(attemptID: attemptID, state: .timedOut)
            }
            defer { timeout.cancel() }
            return await withCheckedContinuation { continuation in
                let immediate = state.withLock { state -> TerminalState? in
                    if let result = state.results[attemptID] { return result }
                    guard state.attempts[attemptID] != nil else {
                        return .stale(reason: "Codex dispatch attempt was not registered.")
                    }
                    state.attempts[attemptID]?.observers.append(continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            self.cancel(attemptID: attemptID)
        }
    }
}
