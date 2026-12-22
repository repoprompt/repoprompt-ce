import Foundation

/// When a stopped root, or a file left out of a finished graph, is tried again.
///
/// Fast retries absorb short faults. This schedule covers the ones that outlast them: each firing
/// makes a single attempt, so a root that never recovers costs about one page every half hour.
package struct WorkspaceCodemapSlowRetrySchedule {
    /// Consecutive delays; the last one repeats.
    let delaysNanoseconds: [UInt64]
    /// Returns 0 ..< 1. Up to a tenth of the delay is added, so roots that stopped together spread out.
    let jitter: @Sendable () -> Double
    let sleep: @Sendable (UInt64) async throws -> Void

    init(
        delaysNanoseconds: [UInt64],
        jitter: @escaping @Sendable () -> Double,
        sleep: @escaping @Sendable (UInt64) async throws -> Void
    ) {
        precondition(!delaysNanoseconds.isEmpty)
        self.delaysNanoseconds = delaysNanoseconds
        self.jitter = jitter
        self.sleep = sleep
    }

    package static let production = Self(
        delaysNanoseconds: [1, 2, 5, 10, 30].map { $0 * 60 * 1_000_000_000 },
        jitter: { Double.random(in: 0 ..< 1) },
        sleep: { try await Task.sleep(nanoseconds: $0) }
    )

    /// - Parameter attempt: 1 for the first slow retry.
    func delayNanoseconds(forAttempt attempt: Int) -> UInt64 {
        let delay = delaysNanoseconds[min(max(attempt, 1), delaysNanoseconds.count) - 1]
        return delay + UInt64(Double(delay / 10) * min(max(jitter(), 0), 1))
    }
}
