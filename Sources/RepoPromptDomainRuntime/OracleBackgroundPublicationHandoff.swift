import Foundation
import os

/// One invocation can reserve work that may only start once its result passes publication checks.
package final class OracleBackgroundPublicationHandoff: Sendable {
    private struct Hooks: Sendable {
        let commit: @Sendable () async throws -> Void
        let abort: @Sendable () -> Void
    }

    private struct State {
        var hooks: Hooks?
        var closed = false
        var abortedInstalledHandoff = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    package func install(commit: @escaping @Sendable () async throws -> Void, abort: @escaping @Sendable () -> Void) throws {
        let installed = state.withLock { state in
            guard !state.closed, state.hooks == nil else { return false }
            state.hooks = Hooks(commit: commit, abort: abort)
            return true
        }
        guard installed else { throw CancellationError() }
    }

    package func abort() {
        let hooks = state.withLock { state in
            state.closed = true
            let hooks = state.hooks
            state.hooks = nil
            if hooks != nil { state.abortedInstalledHandoff = true }
            return hooks
        }
        hooks?.abort()
    }

    package func publish() async throws {
        let hooks = try state.withLock { state in
            guard !state.abortedInstalledHandoff else { throw CancellationError() }
            state.closed = true
            let hooks = state.hooks
            state.hooks = nil
            return hooks
        }
        guard let hooks else { return }
        do {
            try await hooks.commit()
        } catch {
            hooks.abort()
            throw error
        }
    }
}
