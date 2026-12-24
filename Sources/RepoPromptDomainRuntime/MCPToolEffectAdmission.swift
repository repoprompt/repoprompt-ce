import Foundation

/// Bounds the withdrawn calls each connection may leave unwinding. Severing the connection used to
/// impose that bound implicitly; past the limit a call falls back to exactly that behavior.
package final class MCPWithdrawnCallLedger: @unchecked Sendable {
    package static let defaultLimitPerConnection = 4
    /// Connection IDs are unique process-wide, so one ledger serves every supervisor.
    package static let shared = MCPWithdrawnCallLedger()

    private let lock = NSLock()
    private let limit: Int
    private var unsettledByConnection: [UUID: Int] = [:]

    package init(limitPerConnection: Int = defaultLimitPerConnection) {
        limit = limitPerConnection
    }

    fileprivate func reserve(_ connectionID: UUID) -> Bool {
        lock.withLock {
            let count = unsettledByConnection[connectionID] ?? 0
            guard count < limit else { return false }
            unsettledByConnection[connectionID] = count + 1
            return true
        }
    }

    fileprivate func release(_ connectionID: UUID) {
        lock.withLock {
            guard let count = unsettledByConnection[connectionID] else { return }
            unsettledByConnection[connectionID] = count > 1 ? count - 1 : nil
        }
    }

    package func unsettledCount(_ connectionID: UUID) -> Int {
        lock.withLock { unsettledByConnection[connectionID] ?? 0 }
    }
}

/// Per-invocation arbiter between a tool body that is about to take effect and the execution
/// watchdog that is about to give up on it. Exactly one side wins, and the loser cannot proceed.
///
/// A bounded call can spend its whole deadline waiting for an actor, before its body has run.
/// Such a call has changed nothing, so it can fail alone. Without this proof the watchdog must
/// assume an uncontained mutation and sever the connection, which also fails every sibling call.
///
/// The default is conservative: entering a host binding counts as entering effects. Only a
/// binding that promises a later claim may defer that boundary, and only once.
package final class MCPToolEffectAdmission: @unchecked Sendable {
    private enum State {
        /// Nothing that can take effect has started.
        case pending
        /// A binding was entered that has not said where its effects begin.
        case hostEntered
        /// The body owns its effects. The watchdog can no longer prove "not started".
        case claimed
        /// The watchdog won. No later claim may succeed.
        case expired
        /// Cancellation or a forced disconnect also prevents later effects, without reserving
        /// a slot or promising the peer that its connection can stay open.
        case revoked
    }

    @TaskLocal package static var current: MCPToolEffectAdmission?

    private let lock = NSLock()
    private var state: State = .pending
    private var didDefer = false
    private var didSettle = false
    private var holdsReservation = false
    private let ledger: MCPWithdrawnCallLedger
    private let connectionID: UUID

    package init(ledger: MCPWithdrawnCallLedger, connectionID: UUID) {
        self.ledger = ledger
        self.connectionID = connectionID
    }

    /// The host is entering a binding. Throws when the watchdog already expired the call.
    package func enterHost() throws {
        try lock.withLock {
            try checkActive()
            if state == .pending { state = .hostEntered }
        }
    }

    /// Called synchronously by a binding whose effects all follow a later `claim()`.
    /// It applies once per invocation, so nested tool use cannot reopen a boundary.
    package func deferToClaim() {
        lock.withLock {
            guard case .hostEntered = state, !didDefer else { return }
            didDefer = true
            state = .pending
        }
    }

    /// Caller holds the lock. A claimed body retains responsibility for its own cleanup.
    private func checkActive() throws {
        guard state != .claimed else { return }
        guard state != .expired, state != .revoked, !Task.isCancelled else { throw MCPToolExecutionCancelledError() }
    }

    /// Check again on the destination actor before resolving a route. Preparation can still
    /// suspend before the tool reaches its definitive effect claim.
    package static func checkCurrent() throws {
        guard let current else { return }
        try current.lock.withLock { try current.checkActive() }
    }

    /// The caller is about to take effect. Idempotent for the winning body.
    package func claim() throws {
        try lock.withLock {
            try checkActive()
            state = .claimed
        }
    }

    /// Returns true only when no body has started, none can start afterwards, and the connection
    /// still has room to leave this call unwinding.
    package func expireIfUnclaimed() -> Bool {
        lock.withLock {
            switch state {
            case .pending:
                if !didSettle {
                    guard ledger.reserve(connectionID) else {
                        state = .revoked
                        return false
                    }
                    holdsReservation = true
                }
                state = .expired
                return true
            case .expired:
                return true
            case .hostEntered:
                state = .revoked
                return false
            case .claimed, .revoked:
                return false
            }
        }
    }

    /// The requester is gone. A body that has not claimed must not take effect on its behalf.
    package func revokeForRequestCancellation() {
        lock.withLock {
            if state == .pending || state == .hostEntered { state = .revoked }
        }
    }

    /// The supervised operation has fully returned, whether or not anyone was still waiting.
    package func operationDidSettle() {
        let shouldRelease = lock.withLock {
            didSettle = true
            defer { holdsReservation = false }
            return holdsReservation
        }
        if shouldRelease { ledger.release(connectionID) }
    }

    /// Calls outside a supervised bounded execution have no watchdog to arbitrate with.
    package static func claimCurrent() throws {
        try current?.claim()
    }
}
