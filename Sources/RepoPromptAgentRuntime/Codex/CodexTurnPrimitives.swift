import Foundation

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

/// MainActor-serialized FIFO ticket gate for Codex turn dispatches.
@MainActor
package final class CodexDispatchSerialGate {
    private var nextTicket: UInt64 = 0
    private var servingTicket: UInt64 = 0
    private var cancelledTickets: Set<UInt64> = []
    private var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]

    package init() {}

    package func issueTicket() -> UInt64 {
        defer { nextTicket &+= 1 }
        return nextTicket
    }

    package func awaitTurn(_ ticket: UInt64) async -> Bool {
        if cancelledTickets.remove(ticket) != nil {
            advancePastCancelledTickets()
            return false
        }
        if ticket == servingTicket {
            return true
        }
        return await withCheckedContinuation { continuation in
            waiters[ticket] = continuation
        }
    }

    package func finish(_ ticket: UInt64) {
        guard ticket == servingTicket else { return }
        servingTicket &+= 1
        advancePastCancelledTickets()
        waiters.removeValue(forKey: servingTicket)?.resume(returning: true)
    }

    package func cancel(_ ticket: UInt64) {
        if let waiter = waiters.removeValue(forKey: ticket) {
            waiter.resume(returning: false)
        }
        cancelledTickets.insert(ticket)
        guard ticket == servingTicket else { return }
        advancePastCancelledTickets()
        waiters.removeValue(forKey: servingTicket)?.resume(returning: true)
    }

    private func advancePastCancelledTickets() {
        while cancelledTickets.remove(servingTicket) != nil {
            servingTicket &+= 1
        }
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
