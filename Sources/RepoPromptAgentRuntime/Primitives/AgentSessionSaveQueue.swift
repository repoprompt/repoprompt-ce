import Foundation
import os

/// The persistence lifetime owns in-flight work, coalescing and drain waiters, not its
/// optional presenter. Completion releases one admitted write and returns whether a
/// subsequent write was requested; the owning runtime schedules that write after release.
package final class AgentSessionSaveQueue: Sendable {
    private struct State {
        var inFlightSessionIDs: Set<UUID> = []
        var requestedWhileInFlight: Set<UUID> = []
        var completionWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package var inFlightSessionIDs: Set<UUID> {
        state.withLock(\.inFlightSessionIDs)
    }

    package init() {}

    #if DEBUG
        func test_waiterCount(sessionID: UUID) -> Int {
            state.withLock { $0.completionWaiters[sessionID]?.count ?? 0 }
        }
    #endif

    package func hasPendingSave(sessionID: UUID) -> Bool {
        state.withLock {
            $0.inFlightSessionIDs.contains(sessionID) || $0.requestedWhileInFlight.contains(sessionID)
        }
    }

    package func begin(sessionID: UUID) -> Bool {
        state.withLock { state in
            guard state.inFlightSessionIDs.insert(sessionID).inserted else {
                state.requestedWhileInFlight.insert(sessionID)
                return false
            }
            return true
        }
    }

    package func requestFollowUp(sessionID: UUID) {
        state.withLock { _ = $0.requestedWhileInFlight.insert(sessionID) }
    }

    /// Deletion withdraws follow-up intent without pretending an admitted effect drained.
    package func discardFollowUp(sessionID: UUID) {
        state.withLock { _ = $0.requestedWhileInFlight.remove(sessionID) }
    }

    package func finish(sessionID: UUID) -> Bool {
        let (waiters, hasFollowUp) = state.withLock { state -> ([CheckedContinuation<Void, Never>], Bool) in
            precondition(state.inFlightSessionIDs.remove(sessionID) != nil)
            let pendingWaiters = state.completionWaiters.removeValue(forKey: sessionID) ?? []
            let followUp = state.requestedWhileInFlight.remove(sessionID) != nil
            return (pendingWaiters, followUp)
        }
        for waiter in waiters {
            waiter.resume()
        }
        return hasFollowUp
    }

    /// Cancellation is not a durable drain acknowledgment. A cancelled caller still waits
    /// for the admitted writer to leave storage before deciding whether it may retire.
    package func waitForInFlightSave(sessionID: UUID) async {
        await withCheckedContinuation { continuation in
            let shouldResumeImmediately = state.withLock { state -> Bool in
                guard state.inFlightSessionIDs.contains(sessionID) else { return true }
                state.completionWaiters[sessionID, default: []].append(continuation)
                return false
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
    }
}
