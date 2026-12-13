import Foundation
import os
import RepoPromptMCPServer

/// Progress is observational: cancelling a heartbeat must not replace an operation's
/// settled partial result. The operation still owns its ordinary cancellation behavior.
enum MCPToolHeartbeat {
    static func runProgress<T: Sendable>(
        connectionID: UUID?, tool: String, stage: String, message: String,
        invocation: ToolInvocationContext, interval: Duration = .seconds(30),
        drainGrace: Duration? = .seconds(2),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let connectionID,
              await ServerNetworkManager.shared.supportsProgressNotifications(connectionID: connectionID)
        else { return try await operation() }
        return try await run(interval: interval, drainGrace: drainGrace) {
            if let remainingSafe = invocation.budget?.remainingSafeSeconds(), remainingSafe <= 5 {
                return
            }
            await MCPInvocationContextBridge.withInvocation(invocation) {
                await ServerNetworkManager.shared.sendProgress(
                    for: connectionID, tool: tool, kind: .heartbeat, stage: stage, message: message
                )
            }
        } operation: {
            try await MCPInvocationContextBridge.withInvocation(invocation) { try await operation() }
        }
    }

    static func run<T: Sendable>(
        interval: Duration = .seconds(30),
        drainGrace: Duration? = nil,
        heartbeat: @escaping @Sendable () async -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let clock = ContinuousClock()
        let heartbeatTask = Task {
            do {
                while !Task.isCancelled {
                    try await clock.sleep(for: interval)
                    try Task.checkCancellation()
                    await heartbeat()
                }
            } catch {
                // Cancellation is the expected completion path for progress delivery.
            }
        }
        let outcome: Result<T, Error>
        do {
            outcome = try await .success(operation())
        } catch {
            outcome = .failure(error)
        }
        heartbeatTask.cancel()
        // Cancellation is cooperative: drain an in-flight progress callback so progress
        // orders before the final response, bounded by `drainGrace` when supplied so a
        // stalled transport cannot block response delivery past client abort deadlines.
        // Note: `withTaskGroup` cannot bound an uninterruptible `Task.value` wait because
        // task groups wait for every child task to exit; use a one-shot continuation race.
        if let drainGrace {
            let settled = OSAllocatedUnfairLock(initialState: false)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                @Sendable func resumeOnce() {
                    let shouldResume = settled.withLock { alreadySettled -> Bool in
                        guard !alreadySettled else { return false }
                        alreadySettled = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume()
                    }
                }
                let graceTask = Task {
                    try? await clock.sleep(for: drainGrace)
                    resumeOnce()
                }
                Task {
                    await heartbeatTask.value
                    graceTask.cancel()
                    resumeOnce()
                }
            }
        } else {
            await heartbeatTask.value
        }
        return try outcome.get()
    }
}
