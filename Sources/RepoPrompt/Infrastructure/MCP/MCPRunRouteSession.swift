import Foundation
import os

/// Explicit run-owned lifecycle states for a single run's MCP route binding.
///
/// Lifetime is bound strictly to the owning run/lease rather than a process-global TTL,
/// so long-running discovery or agent runs never lose committed-route proof after 120s
/// or after orderly child-socket detachment (`peer_eof`).
enum MCPRunRouteSessionState: Equatable {
    case pending
    case admitted(connectionID: UUID)
    case detached(connectionID: UUID)
    case failed(MCPRoutingWaitFailure)
    case closed
}

/// Thread-safe, run-owned state machine tracking a run's MCP route binding across
/// initial admission, orderly detachment, replacement processes, and teardown.
final class MCPRunRouteSession: @unchecked Sendable {
    let runID: UUID
    let policyID: UUID?
    let runBindingTicket: String?

    private let stateLock: OSAllocatedUnfairLock<MCPRunRouteSessionState>

    init(
        runID: UUID,
        policyID: UUID? = nil,
        runBindingTicket: String? = nil,
        initialState: MCPRunRouteSessionState = .pending
    ) {
        self.runID = runID
        self.policyID = policyID
        self.runBindingTicket = runBindingTicket
        stateLock = OSAllocatedUnfairLock(initialState: initialState)
    }

    var state: MCPRunRouteSessionState {
        stateLock.withLock { $0 }
    }

    /// True once a connection has been authoritatively admitted for this policy generation,
    /// including after an orderly `peer_eof` detach at provider completion.
    var hasCommittedRoute: Bool {
        stateLock.withLock {
            switch $0 {
            case .admitted, .detached:
                true
            case .pending, .failed, .closed:
                false
            }
        }
    }

    /// Connection ID currently attached in `.admitted`, or `nil` otherwise.
    var activeConnectionID: UUID? {
        stateLock.withLock {
            if case let .admitted(connectionID) = $0 { return connectionID }
            return nil
        }
    }

    /// Most recent committed connection ID across `.admitted` and `.detached`.
    var lastCommittedConnectionID: UUID? {
        stateLock.withLock {
            switch $0 {
            case let .admitted(connectionID), let .detached(connectionID):
                connectionID
            case .pending, .failed, .closed:
                nil
            }
        }
    }

    /// Transitions `.pending`, `.admitted`, or `.detached` into `.admitted(connectionID)`.
    /// Terminal `.failed` and `.closed` states cannot be reopened.
    @discardableResult
    func recordAdmitted(connectionID: UUID) -> Bool {
        stateLock.withLock { current in
            switch current {
            case .pending, .admitted, .detached:
                current = .admitted(connectionID: connectionID)
                return true
            case .failed, .closed:
                return false
            }
        }
    }

    /// Transitions `.admitted(connectionID)` into `.detached(connectionID)`.
    /// Detaching a non-matching connection does not clear a newer admitted connection.
    @discardableResult
    func recordDetached(connectionID: UUID) -> Bool {
        stateLock.withLock { current in
            guard case let .admitted(activeID) = current, activeID == connectionID else {
                return false
            }
            current = .detached(connectionID: connectionID)
            return true
        }
    }

    /// Transitions `.pending` into `.failed(failure)`. Once a route has committed or closed,
    /// late failure signals cannot erase committed history.
    @discardableResult
    func recordFailed(_ failure: MCPRoutingWaitFailure) -> Bool {
        stateLock.withLock { current in
            guard case .pending = current else { return false }
            current = .failed(failure)
            return true
        }
    }

    func close() {
        stateLock.withLock { current in
            current = .closed
        }
    }
}
