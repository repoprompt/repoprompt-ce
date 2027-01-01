import Foundation

// SEARCH-HELPER: usage refresh policy, admission, display cadence, backoff, single authority
//
// One place decides when provider usage is read. Every provider service embeds the same
// `ProviderUsageAdmission` and `ProviderUsageDisplayLoop`, parameterized by a
// `ProviderUsageRefreshPolicy`. Nothing here runs on the main actor.

/// Every number that decides when a provider's usage is read.
package struct ProviderUsageRefreshPolicy: Equatable {
    /// Minimum gap between explicit user refreshes (spam guard only).
    package var manualMinimumGap: TimeInterval
    /// Minimum gap between automatic (display cadence / foreground) attempts after a
    /// successful or non-failing attempt.
    package var automaticMinimumGap: TimeInterval
    /// Minimum gap for activity-triggered reads (a finished turn / run).
    package var activityMinimumGap: TimeInterval
    /// While a surface is visible and the app is active, re-read once a reading is this old.
    /// Required for every provider so no visible surface ever falls back to a multi-hour
    /// window-staleness horizon (such as 75 min for 5-hour or 42 h for weekly windows).
    package var displayMaximumAge: TimeInterval
    /// How often the display cadence re-checks against the wall clock. Bounded, so system
    /// sleep or a clock change cannot strand a due refresh.
    package var evaluationInterval: TimeInterval
    package var failureBackoffBase: TimeInterval
    package var failureBackoffMaximum: TimeInterval
    /// Router advisory reads: minimum reading age before one is spent.
    package var advisoryMinimumAge: TimeInterval
    /// Durable rolling-day cap for router advisory reads (CLI-backed providers).
    package var advisoryDailyLimit: Int

    package init(
        manualMinimumGap: TimeInterval,
        automaticMinimumGap: TimeInterval,
        activityMinimumGap: TimeInterval,
        displayMaximumAge: TimeInterval,
        evaluationInterval: TimeInterval = 60,
        failureBackoffBase: TimeInterval = 60,
        failureBackoffMaximum: TimeInterval = 30 * 60,
        advisoryMinimumAge: TimeInterval,
        advisoryDailyLimit: Int
    ) {
        self.manualMinimumGap = manualMinimumGap
        self.automaticMinimumGap = automaticMinimumGap
        self.activityMinimumGap = activityMinimumGap
        self.displayMaximumAge = displayMaximumAge
        self.evaluationInterval = evaluationInterval
        self.failureBackoffBase = failureBackoffBase
        self.failureBackoffMaximum = failureBackoffMaximum
        self.advisoryMinimumAge = advisoryMinimumAge
        self.advisoryDailyLimit = advisoryDailyLimit
    }

    /// Claude has no push channel and its SDK run events rarely carry a percentage, so the
    /// CLI read is the only real source. Each read launches a short-lived `claude` process:
    /// kept within 10 minutes while active and visible, refreshed shortly after a turn finishes
    /// (at most once per 3 minutes), and idle while the app is out of focus.
    package static let claudeCLI = Self(
        manualMinimumGap: 10,
        automaticMinimumGap: 5 * 60,
        activityMinimumGap: 3 * 60,
        displayMaximumAge: 10 * 60,
        advisoryMinimumAge: 30 * 60,
        advisoryDailyLimit: 12
    )

    /// Grouped quota from `agy usage --json`. Kept within 10 minutes while active and visible,
    /// refreshed after a turn finishes (at most once per 3 minutes), and idle while the app is
    /// out of focus.
    package static let antigravityCLI = Self(
        manualMinimumGap: 10,
        automaticMinimumGap: 5 * 60,
        activityMinimumGap: 3 * 60,
        displayMaximumAge: 10 * 60,
        advisoryMinimumAge: 30 * 60,
        advisoryDailyLimit: 12
    )

    /// Codex reads are cheap RPCs on an already-owned app-server process. Because the quota
    /// process is intentionally separate from Agent Mode's runner processes, it cannot rely
    /// solely on `account/rateLimits/updated` pushes: keep visible readings within 5 minutes
    /// while active and refresh after a turn finishes (at most once per minute).
    package static let codexAppServer = Self(
        manualMinimumGap: 0,
        automaticMinimumGap: 3 * 60,
        activityMinimumGap: 60,
        displayMaximumAge: 5 * 60,
        advisoryMinimumAge: 10 * 60,
        advisoryDailyLimit: .max
    )
}

/// Pure admission state shared by every provider: last attempt, failure backoff, and an
/// explicit provider rate limit. Value type, so it is trivially testable.
package struct ProviderUsageAdmission: Equatable {
    package private(set) var lastAttempt: Date?
    /// Explicit provider instruction (rate limited / retry-after). Blocks every trigger.
    package private(set) var rateLimitedUntil: Date?
    /// Generic failure backoff. Blocks automatic triggers only; the user can always retry.
    package private(set) var backoffUntil: Date?
    package private(set) var failureCount = 0

    package init() {}

    package func permits(_ trigger: ProviderUsageRefreshTrigger, now: Date, policy: ProviderUsageRefreshPolicy) -> Bool {
        if let rateLimitedUntil, now < rateLimitedUntil { return false }
        if trigger == .manual {
            if let lastAttempt, now.timeIntervalSince(lastAttempt) < policy.manualMinimumGap { return false }
            return true
        }
        // After a failure, exponential backoff governs retry timing rather than locking out
        // recovery behind the longer steady-state automaticMinimumGap.
        if let backoffUntil {
            return now >= backoffUntil
        }
        let gap: TimeInterval = switch trigger {
        case .manual: policy.manualMinimumGap
        case .activity: policy.activityMinimumGap
        case .display, .foreground: policy.automaticMinimumGap
        }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < gap { return false }
        return true
    }

    /// Records an admitted attempt and returns the previous one, so a cancelled read can
    /// give its admission back instead of silently burning a whole gap.
    package mutating func begin(at now: Date) -> Date? {
        defer { lastAttempt = now }
        return lastAttempt
    }

    package mutating func cancel(restoring previous: Date?) {
        lastAttempt = previous
    }

    package mutating func succeed() {
        failureCount = 0
        backoffUntil = nil
        rateLimitedUntil = nil
    }

    package mutating func fail(_ error: ProviderQuotaReadError?, now: Date, policy: ProviderUsageRefreshPolicy) {
        failureCount = min(failureCount + 1, 8)
        let exponential = policy.failureBackoffBase * pow(2, Double(failureCount - 1))
        var backoff = now.addingTimeInterval(min(exponential, policy.failureBackoffMaximum))
        switch error {
        case let .rateLimited(until):
            rateLimitedUntil = until
        case let .accountInvalidated(retryAt):
            rateLimitedUntil = retryAt
        case .needsConsent, .signInRequired, .insufficientScope, .cliUnavailable, .antigravityCLIUnavailable, .antigravityUsageUnsupported:
            // Needs a user action elsewhere; automatic retries stay rare.
            backoff = now.addingTimeInterval(policy.failureBackoffMaximum)
        default:
            break
        }
        backoffUntil = backoff
    }

    package mutating func reset() {
        self = Self()
    }
}

/// When a visible reading should be re-read, ignoring admission gates.
package enum ProviderUsageDisplayCadence {
    /// The earliest of: each window's staleness horizon, its declared reset, and the policy's
    /// maximum display age. With no reading, now.
    package static func refreshDue(for snapshot: ProviderQuotaSnapshot?, policy: ProviderUsageRefreshPolicy, now: Date) -> Date {
        guard let snapshot else { return now }
        let windows = snapshot.buckets.flatMap(\.windows)
        guard !windows.isEmpty else {
            return snapshot.observedAt.addingTimeInterval(min(policy.displayMaximumAge, ProviderQuotaSnapshot.defaultStaleHorizon))
        }
        var due = Date.distantFuture
        for window in windows {
            let horizon = window.windowDuration.map { max($0 * ProviderQuotaSnapshot.windowStaleFraction, 60) }
                ?? ProviderQuotaSnapshot.defaultStaleHorizon
            due = min(due, window.observedAt.addingTimeInterval(min(horizon, policy.displayMaximumAge)))
            if let resetsAt = window.resetsAt, resetsAt > window.observedAt {
                due = min(due, resetsAt)
            }
        }
        return due
    }

    /// Newest observation across windows (or the snapshot time when it has none).
    package static func newestObservation(in snapshot: ProviderQuotaSnapshot) -> Date {
        snapshot.buckets.flatMap(\.windows).map(\.observedAt).max() ?? snapshot.observedAt
    }
}

/// The display cadence task a provider actor owns. It exists only while display demand,
/// enablement, and app activity all hold; the first evaluation is immediate.
package struct ProviderUsageDisplayLoop {
    private var task: Task<Void, Never>?

    package init() {}

    package var isRunning: Bool {
        task != nil
    }

    /// `evaluate` returns `false` once its owner is gone, which ends the loop even if the
    /// owner was released without stopping it.
    package mutating func start(interval: TimeInterval, evaluate: @escaping @Sendable () async -> Bool) {
        guard task == nil else { return }
        let nanoseconds = UInt64(max(interval, 0.01) * 1_000_000_000)
        task = Task {
            while !Task.isCancelled, await evaluate() {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        }
    }

    package mutating func stop() {
        task?.cancel()
        task = nil
    }
}
