import Foundation
import os

package enum CodexTurnKind: String, Equatable {
    case user
    case compact
    case review
    case unknown
}

package struct CodexHookGateBindingIdentity: Equatable {
    package let controllerInstanceID: ObjectIdentifier
    package let controllerGeneration: UUID

    package init(controllerInstanceID: ObjectIdentifier, controllerGeneration: UUID) {
        self.controllerInstanceID = controllerInstanceID
        self.controllerGeneration = controllerGeneration
    }
}

package struct CodexAuthoritativeTurnIdentity: Equatable {
    package let threadID: String
    package let turnID: String
    package let turnKind: CodexTurnKind
    package let controllerInstanceID: ObjectIdentifier
    package let controllerGeneration: UUID
    package let runID: UUID?
    package let runAttemptID: UUID

    package init(
        threadID: String,
        turnID: String,
        turnKind: CodexTurnKind,
        controllerInstanceID: ObjectIdentifier,
        controllerGeneration: UUID,
        runID: UUID?,
        runAttemptID: UUID
    ) {
        self.threadID = threadID
        self.turnID = turnID
        self.turnKind = turnKind
        self.controllerInstanceID = controllerInstanceID
        self.controllerGeneration = controllerGeneration
        self.runID = runID
        self.runAttemptID = runAttemptID
    }
}

package struct CodexAnonymousTurnLiveness: Equatable {
    package let threadID: String
    package let turnKind: CodexTurnKind
    package let controllerInstanceID: ObjectIdentifier
    package let controllerGeneration: UUID
    package let runID: UUID?
    package let runAttemptID: UUID

    package init(
        threadID: String,
        turnKind: CodexTurnKind,
        controllerInstanceID: ObjectIdentifier,
        controllerGeneration: UUID,
        runID: UUID?,
        runAttemptID: UUID
    ) {
        self.threadID = threadID
        self.turnKind = turnKind
        self.controllerInstanceID = controllerInstanceID
        self.controllerGeneration = controllerGeneration
        self.runID = runID
        self.runAttemptID = runAttemptID
    }
}

package enum CodexFallbackOrigin: Equatable {
    case manual
    case mcp(attemptID: UUID)

    package var isMCP: Bool {
        switch self {
        case .mcp:
            true
        case .manual:
            false
        }
    }
}

/// Lock-serialized FIFO ticket gate for Codex turn dispatches.
package final class CodexDispatchSerialGate: Sendable {
    private struct State {
        var nextTicket: UInt64 = 0
        var servingTicket: UInt64 = 0
        var cancelledTickets: Set<UInt64> = []
        var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]

        var admitted = false

        func isPending(_ ticket: UInt64) -> Bool {
            ticket >= servingTicket && ticket < nextTicket
                && !(ticket == servingTicket && admitted)
                && !cancelledTickets.contains(ticket)
        }

        /// Only the queue head consumes cancellation markers. A late waiter must
        /// not clear a future skip while its predecessor still owns the gate.
        mutating func advance() -> CheckedContinuation<Bool, Never>? {
            servingTicket += 1
            while cancelledTickets.remove(servingTicket) != nil {
                servingTicket += 1
            }
            let next = waiters.removeValue(forKey: servingTicket)
            admitted = next != nil
            return next
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    #if DEBUG
        package var test_waitingTicketCount: Int {
            state.withLock { $0.waiters.count }
        }
    #endif

    package func issueTicket() -> UInt64 {
        state.withLock { state in
            defer { state.nextTicket &+= 1 }
            return state.nextTicket
        }
    }

    package func awaitTurn(_ ticket: UInt64) async -> Bool {
        await withCheckedContinuation { continuation in
            let immediateResult = state.withLock { state -> Bool? in
                guard state.isPending(ticket), state.waiters[ticket] == nil else { return false }
                if ticket == state.servingTicket {
                    state.admitted = true
                    return true
                }
                state.waiters[ticket] = continuation
                return nil
            }
            if let immediateResult {
                continuation.resume(returning: immediateResult)
            }
        }
    }

    package func finish(_ ticket: UInt64) {
        let nextWaiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard ticket == state.servingTicket, ticket < state.nextTicket else { return nil }
            return state.advance()
        }
        nextWaiter?.resume(returning: true)
    }

    package func cancel(_ ticket: UInt64) {
        let (cancelledWaiter, nextWaiter) = state.withLock { state -> (CheckedContinuation<Bool, Never>?, CheckedContinuation<Bool, Never>?) in
            guard state.isPending(ticket) else { return (nil, nil) }
            if ticket == state.servingTicket {
                return (nil, state.advance())
            }
            state.cancelledTickets.insert(ticket)
            return (state.waiters.removeValue(forKey: ticket), nil)
        }
        cancelledWaiter?.resume(returning: false)
        nextWaiter?.resume(returning: true)
    }
}

package struct CodexFallbackBlockingTurn: Equatable {
    package let threadID: String
    package let turnID: String
    package let controllerInstanceID: ObjectIdentifier
    package let controllerGeneration: UUID
    package let runID: UUID?
    package let runAttemptID: UUID

    package init(
        threadID: String,
        turnID: String,
        controllerInstanceID: ObjectIdentifier,
        controllerGeneration: UUID,
        runID: UUID?,
        runAttemptID: UUID
    ) {
        self.threadID = threadID
        self.turnID = turnID
        self.controllerInstanceID = controllerInstanceID
        self.controllerGeneration = controllerGeneration
        self.runID = runID
        self.runAttemptID = runAttemptID
    }
}

package struct CodexPendingSteerLifecycleReconciliation: Equatable {
    package let priorIdentity: CodexAuthoritativeTurnIdentity
    package let acceptedDispatchTurnID: String

    package init(
        priorIdentity: CodexAuthoritativeTurnIdentity,
        acceptedDispatchTurnID: String
    ) {
        self.priorIdentity = priorIdentity
        self.acceptedDispatchTurnID = acceptedDispatchTurnID
    }
}

package enum CodexFallbackQueueState: Equatable {
    case queued
    case eligibleForSuccessor(completedTurnID: String)
    case dispatching
    case awaitingLifecycleStart
    case lifecycleStarted
}
