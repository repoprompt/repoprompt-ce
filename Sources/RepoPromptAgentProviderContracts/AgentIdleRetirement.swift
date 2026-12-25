import os

/// The provider owns admission. Its caller can detach on another actor only if
/// no new work reached the provider between checking for idle and committing.
package struct AgentIdleRetirement {
    package final class Claim: Sendable {
        private enum State { case pending, invalidated, committed }
        private let state = OSAllocatedUnfairLock(initialState: State.pending)

        package func commit() -> Bool {
            state.withLock {
                guard $0 == .pending else { return false }
                $0 = .committed
                return true
            }
        }

        fileprivate func invalidate() -> Bool {
            state.withLock {
                guard $0 != .committed else { return false }
                $0 = .invalidated
                return true
            }
        }
    }

    private var current: Claim?

    package init() {}

    /// New work wins until the caller commits. Only shutdown can follow a commit.
    package mutating func admitWork() -> Bool {
        guard let current else { return true }
        guard current.invalidate() else { return false }
        self.current = nil
        return true
    }

    package mutating func claim() -> Claim? {
        guard admitWork() else { return nil }
        let claim = Claim()
        current = claim
        return claim
    }
}
