import Foundation
import os

/// Provider-neutral description of one routable model option, sufficient for usage balancing.
/// Callers adapt their own routing candidates into this shape; no app routing types leak in.
package struct ProviderUsageModelOption: Equatable {
    /// Key used to attribute quota snapshots (for example the agent provider raw value).
    package var provider: String
    /// Options sharing a peer class are considered comparable; `nil` never balances.
    package var peerClass: String?
    /// Native model aliases whose model-scoped quota buckets apply to this option.
    package var modelAliases: Set<String>
    /// Paid "Fast" options are never chosen by balancing.
    package var isPaidFast: Bool

    package init(provider: String, peerClass: String?, modelAliases: Set<String>, isPaidFast: Bool) {
        self.provider = provider
        self.peerClass = peerClass
        self.modelAliases = modelAliases
        self.isPaidFast = isPaidFast
    }
}

/// Attributed memory cache over `ProviderUsageBalancePolicy`. No provider IO, timer, or external disclosure.
package final class ProviderUsageBalancer: Sendable {
    private struct State {
        var snapshots: [String: ProviderQuotaSnapshot] = [:]
        var onRoutingActivity: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Invoked only when a balanceable peer exists, so callers can schedule a bounded refresh.
    package var onRoutingActivity: (@Sendable () -> Void)? {
        get { state.withLock(\.onRoutingActivity) }
        set { state.withLock { $0.onRoutingActivity = newValue } }
    }

    package init() {}

    @discardableResult
    package func update(_ snapshot: ProviderQuotaSnapshot?, provider: String) -> Bool {
        state.withLock { state in
            guard state.snapshots[provider] != snapshot else { return false }
            state.snapshots[provider] = snapshot
            return true
        }
    }

    @discardableResult
    package func clear() -> Bool {
        state.withLock { state in
            guard !state.snapshots.isEmpty else { return false }
            state.snapshots.removeAll()
            return true
        }
    }

    /// Returns the index in `options` of the comparable peer to use instead of `selected`, or `nil` to keep it.
    /// Identical inputs always yield the same answer.
    package func preferredPeerIndex(
        selected: ProviderUsageModelOption,
        options: [ProviderUsageModelOption],
        strategy: ProviderUsageBalancePolicy.Strategy,
        now: Date = Date()
    ) -> Int? {
        guard let peerClass = selected.peerClass,
              let index = options.firstIndex(where: {
                  $0.peerClass == peerClass && $0.provider != selected.provider && !$0.isPaidFast
              }) else { return nil }
        let (snapshots, onActivity) = state.withLock { ($0.snapshots, $0.onRoutingActivity) }
        // Only a balanceable decision justifies refreshing usage readings.
        onActivity?()
        let preferPeer = ProviderUsageBalancePolicy.preferPeer(
            base: Self.reading(for: selected, snapshots: snapshots, now: now),
            peer: Self.reading(for: options[index], snapshots: snapshots, now: now),
            strategy: strategy
        )
        return preferPeer ? index : nil
    }

    /// The provider whose plan usage is critical enough that it alone should receive new work, plus
    /// the indices of its usable options (comparable, not paid Fast, not model-limited). `nil` keeps
    /// mixed routing. Only providers offering comparable options are weighed against each other.
    package func usageOverride(
        options: [ProviderUsageModelOption],
        thresholds: ProviderUsageBalancePolicy.OverrideThresholds = .standard,
        now: Date = Date()
    ) -> (provider: String, reason: ProviderUsageBalancePolicy.OverrideReason, indices: [Int])? {
        var providers: [String] = []
        for option in options where option.peerClass != nil && !providers.contains(option.provider) {
            providers.append(option.provider)
        }
        guard providers.count >= 2 else { return nil }
        let (snapshots, onActivity) = state.withLock { ($0.snapshots, $0.onRoutingActivity) }
        onActivity?()
        let readings = providers.map { ProviderUsageBalancePolicy.reading(snapshots[$0], now: now) }
        for (index, provider) in providers.enumerated() {
            // Dominance must hold against every other provider, not just one of them.
            let reasons = readings.indices.filter { $0 != index }.compactMap {
                ProviderUsageBalancePolicy.overrideReason(readings[index], over: readings[$0], thresholds: thresholds)
            }
            guard reasons.count == providers.count - 1, let reason = reasons.first else { continue }
            let usable = options.indices.filter { position in
                let option = options[position]
                guard option.provider == provider, option.peerClass != nil, !option.isPaidFast else { return false }
                let value = Self.reading(for: option, snapshots: snapshots, now: now)
                return !value.blocked && !value.nearLimit
            }
            return usable.isEmpty ? nil : (provider, reason, usable)
        }
        return nil
    }

    private static func reading(
        for option: ProviderUsageModelOption,
        snapshots: [String: ProviderQuotaSnapshot],
        now: Date
    ) -> ProviderUsageBalancePolicy.Reading {
        ProviderUsageBalancePolicy.reading(snapshots[option.provider], now: now, modelAliases: option.modelAliases)
    }
}
