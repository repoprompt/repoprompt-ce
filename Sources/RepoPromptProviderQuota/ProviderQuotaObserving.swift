import Foundation

/// Why a consumer subscribes.
///
/// Display demand (a visible pill or Settings pane) lets the provider keep its reading fresh
/// on its own display cadence while the app is active. Passive demand (routing/balancing)
/// only observes the shared cache and never schedules acquisition by itself.
package enum ProviderUsageDemand: Equatable {
    case display
    case passive
}

/// Every acquisition request names its trigger. The provider's single
/// `ProviderUsageRefreshPolicy` + `ProviderUsageAdmission` decide whether it spends a read.
package enum ProviderUsageRefreshTrigger: Equatable {
    /// Explicit user action. Skips failure backoff; still honours an explicit provider rate
    /// limit and the short manual spam gap.
    case manual
    /// Display cadence. Scheduled by the provider itself while display demand exists.
    case display
    /// The app became active or woke from sleep while active.
    case foreground
    /// Provider activity that probably changed usage (for example a finished turn or run).
    case activity
}

/// One published value: the provider status plus whether a read is in flight, so surfaces
/// can show "updating" for real work only, whatever triggered it.
package struct ProviderUsageUpdate: Equatable {
    package let status: ProviderQuotaStatus
    package let isReading: Bool

    package init(status: ProviderQuotaStatus, isReading: Bool) {
        self.status = status
        self.isReading = isReading
    }

    package static let disabled = Self(status: .disabled, isReading: false)
}

/// Shared provider seam. Acquisition, scheduling, admission, caching, and publication are
/// provider-owned and actor-isolated; consumers only declare demand and triggers, so no
/// refresh decision ever runs on the main actor.
package protocol ProviderQuotaObserving: Sendable {
    /// Subscribe with an explicit demand. The current value is yielded immediately;
    /// terminating the stream releases the lease.
    func subscribe(_ demand: ProviderUsageDemand) async -> AsyncStream<ProviderUsageUpdate>
    /// Acquisition consent. Disabling discards the cache and stops all work.
    func setEnabled(_ enabled: Bool) async
    /// App activity. The display cadence runs only while the app is active; becoming active
    /// is a `.foreground` trigger.
    func setAppActive(_ active: Bool) async
    func refresh(_ trigger: ProviderUsageRefreshTrigger) async
    /// Cached, non-acquiring lookup. Implementations must never start IO here.
    func latestSnapshot() async -> ProviderQuotaSnapshot?
}

/// Equality-gated, in-memory status for any quota provider.
package enum ProviderQuotaStatus: Equatable {
    case disabled
    case idle
    case loading
    case loaded(ProviderQuotaSnapshot)
    case unavailable(reason: String)
    case failed(reason: String, previous: ProviderQuotaSnapshot?)

    /// The reading a surface can still show for this status, if any.
    package var snapshot: ProviderQuotaSnapshot? {
        switch self {
        case let .loaded(snapshot): snapshot
        case let .failed(_, previous): previous
        default: nil
        }
    }
}
