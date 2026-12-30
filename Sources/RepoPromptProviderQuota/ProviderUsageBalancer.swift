import Foundation
import os

/// Provider-neutral description of one routable model option, sufficient for usage balancing.
/// Callers adapt their own routing candidates into this shape; no app routing types leak in.
package struct ProviderUsageModelOption: Equatable {
    /// Key used to attribute quota snapshots (for example the agent provider raw value).
    package var provider: String
    /// Independent quota budget identity (for example `"codexExec"`, `"claudeCode"`,
    /// `"antigravity:gemini"`, `"antigravity:3p"`). Options sharing a `quotaPoolID` share one
    /// quota budget and are never balanced against each other.
    package var quotaPoolID: String
    /// Optional provider-defined quota group inside `provider`'s snapshot (e.g. `"gemini"` or `"3p"`).
    package var quotaGroup: String?
    /// Options sharing a peer class are considered comparable; `nil` never balances.
    package var peerClass: String?
    /// Native model aliases whose model-scoped quota buckets apply to this option.
    package var modelAliases: Set<String>
    /// Paid "Fast" options are never chosen by balancing.
    package var isPaidFast: Bool

    package init(
        provider: String,
        peerClass: String?,
        modelAliases: Set<String>,
        isPaidFast: Bool,
        quotaPoolID: String? = nil,
        quotaGroup: String? = nil
    ) {
        self.provider = provider
        self.quotaPoolID = quotaPoolID ?? provider
        self.quotaGroup = quotaGroup
        self.peerClass = peerClass
        self.modelAliases = modelAliases
        self.isPaidFast = isPaidFast
    }
}

/// Read-only diagnostic projection for one quota pool at a point in time.
package struct ProviderUsagePoolDiagnostic: Equatable, Identifiable {
    package var id: String {
        quotaPoolID
    }

    package let provider: String
    package let quotaPoolID: String
    package let quotaGroup: String?
    package let reading: ProviderUsageBalancePolicy.Reading
    package let score: Double?
    package let snapshotObservedAt: Date?
}

/// Attributed memory cache over `ProviderUsageBalancePolicy`. No provider IO, timer, or external disclosure.
package final class ProviderUsageBalancer: Sendable {
    private let readings = OSAllocatedUnfairLock(initialState: [String: ProviderQuotaSnapshot]())

    /// The caller may synchronously discard readings for an old account. Reconcile outside
    /// the lock, then take one consistent snapshot for the whole routing decision.
    private func reconciledSnapshots(_ onRoutingActivity: () -> Void) -> [String: ProviderQuotaSnapshot] {
        onRoutingActivity()
        return readings.withLock { $0 }
    }

    package init() {}

    @discardableResult
    package func update(_ snapshot: ProviderQuotaSnapshot?, provider: String) -> Bool {
        readings.withLock { snapshots in
            guard snapshots[provider] != snapshot else { return false }
            snapshots[provider] = snapshot
            return true
        }
    }

    @discardableResult
    package func clear() -> Bool {
        readings.withLock { snapshots in
            guard !snapshots.isEmpty else { return false }
            snapshots.removeAll()
            return true
        }
    }

    /// Snapshot of current readings for Settings diagnostics and tooltips. Never triggers IO.
    package func poolDiagnostics(
        pools: [(provider: String, quotaPoolID: String, quotaGroup: String?)],
        strategy: ProviderUsageBalancePolicy.Strategy,
        now: Date = Date()
    ) -> [ProviderUsagePoolDiagnostic] {
        let snapshots = readings.withLock { $0 }
        return pools.map { pool in
            let snapshot = snapshots[pool.provider]
            let reading = ProviderUsageBalancePolicy.reading(snapshot, now: now, quotaGroup: pool.quotaGroup)
            return ProviderUsagePoolDiagnostic(
                provider: pool.provider,
                quotaPoolID: pool.quotaPoolID,
                quotaGroup: pool.quotaGroup,
                reading: reading,
                score: ProviderUsageBalancePolicy.score(reading, strategy: strategy),
                snapshotObservedAt: snapshot?.observedAt
            )
        }
    }

    /// Returns the index in `options` of the best comparable peer to use instead of `selected`,
    /// or `nil` to keep it. Evaluates all eligible peers across N quota pools deterministically.
    package func preferredPeerIndex(
        selected: ProviderUsageModelOption,
        options: [ProviderUsageModelOption],
        strategy: ProviderUsageBalancePolicy.Strategy,
        now: Date = Date(),
        onRoutingActivity: () -> Void = {}
    ) -> Int? {
        guard let peerClass = selected.peerClass else { return nil }
        let eligibleIndices = options.indices.filter { index in
            let option = options[index]
            return option.peerClass == peerClass
                && option.quotaPoolID != selected.quotaPoolID
                && !option.isPaidFast
        }
        guard !eligibleIndices.isEmpty else { return nil }
        let snapshots = reconciledSnapshots(onRoutingActivity)
        let baseReading = Self.reading(for: selected, snapshots: snapshots, now: now)

        var best: (index: Int, reading: ProviderUsageBalancePolicy.Reading, score: Double?, poolID: String)?
        for index in eligibleIndices {
            let candidate = options[index]
            let peerReading = Self.reading(for: candidate, snapshots: snapshots, now: now)
            guard ProviderUsageBalancePolicy.preferPeer(
                base: baseReading,
                peer: peerReading,
                strategy: strategy
            ) else { continue }
            let candidateScore = ProviderUsageBalancePolicy.score(peerReading, strategy: strategy)
            if let current = best {
                if Self.isBetterPeer(
                    lhs: (peerReading, candidateScore, candidate.quotaPoolID, index),
                    than: (current.reading, current.score, current.poolID, current.index)
                ) {
                    best = (index, peerReading, candidateScore, candidate.quotaPoolID)
                }
            } else {
                best = (index, peerReading, candidateScore, candidate.quotaPoolID)
            }
        }
        return best?.index
    }

    /// Narrows `options` when quota pressure requires excluding limited pools or concentrating work
    /// onto one dominant pool. Respects `strategy`:
    /// - `.nearLimits` only excludes blocked / near-limit pools (retaining all healthy pools).
    /// - `.evenPace` / `.expiringQuota` also allow single-pool dominance for expiring or lopsided
    ///   weekly quota when `allowDominanceOverride` is true.
    ///
    /// Returns `nil` when mixed routing across all pools should remain in charge.
    package func usageOverride(
        options: [ProviderUsageModelOption],
        strategy: ProviderUsageBalancePolicy.Strategy = .evenPace,
        allowDominanceOverride: Bool = true,
        selected: ProviderUsageModelOption? = nil,
        thresholds: ProviderUsageBalancePolicy.OverrideThresholds = .standard,
        now: Date = Date(),
        onRoutingActivity: () -> Void = {}
    ) -> (provider: String, reason: ProviderUsageBalancePolicy.OverrideReason, indices: [Int])? {
        var pools: [PoolDescriptor] = []
        for option in options where option.peerClass != nil && !option.isPaidFast {
            if !pools.contains(where: { $0.poolID == option.quotaPoolID }) {
                pools.append(PoolDescriptor(poolID: option.quotaPoolID, provider: option.provider, quotaGroup: option.quotaGroup))
            }
        }
        guard pools.count >= 2 else { return nil }
        let snapshots = reconciledSnapshots(onRoutingActivity)
        let poolReadings = pools.map { pool in
            ProviderUsageBalancePolicy.reading(snapshots[pool.provider], now: now, quotaGroup: pool.quotaGroup)
        }

        // 1. Hard limit protection (all strategies): if any pool is blocked or near limit, exclude
        // blocked/near-limit options while keeping ALL remaining healthy pools rather than forcing
        // all-or-nothing single-provider dominance.
        let anyPoolLimited = poolReadings.contains { $0.blocked || ($0.known && $0.nearLimit) }
        if anyPoolLimited {
            let healthyIndices = options.indices.filter { position in
                let option = options[position]
                guard option.peerClass != nil, !option.isPaidFast else { return false }
                let value = Self.reading(for: option, snapshots: snapshots, now: now)
                return !value.blocked && !value.nearLimit
            }
            let knownHealthyIndices = healthyIndices.filter { position in
                Self.reading(for: options[position], snapshots: snapshots, now: now).known
            }
            let anyPoolBlocked = poolReadings.contains { $0.blocked }
            let chosenIndices = !knownHealthyIndices.isEmpty ? knownHealthyIndices : (anyPoolBlocked ? healthyIndices : [])
            if !chosenIndices.isEmpty {
                let distinctPools = Set(chosenIndices.map { options[$0].quotaPoolID })
                if distinctPools.count < pools.count {
                    // Check if one remaining pool also critically dominates on expiring/lopsided.
                    if allowDominanceOverride, strategy != .nearLimits, distinctPools.count >= 2,
                       let dominant = Self.dominantPoolOverride(
                           descriptors: pools,
                           poolReadings: poolReadings,
                           options: options,
                           snapshots: snapshots,
                           strategy: strategy,
                           thresholds: thresholds,
                           now: now
                       )
                    {
                        return dominant
                    }
                    // A router can exclude a limited pool before choosing. A concrete starting
                    // model should move for a limit only if that model itself is under pressure.
                    if let selected {
                        let origin = Self.reading(for: selected, snapshots: snapshots, now: now)
                        guard origin.blocked || origin.nearLimit else { return nil }
                    }
                    let primaryProvider = options[chosenIndices[0]].provider
                    return (primaryProvider, .limit, chosenIndices)
                }
            }
        }

        // 2. Expiring / lopsided dominance override (only when strategy balances pace/expiry).
        guard allowDominanceOverride, strategy != .nearLimits else { return nil }
        return Self.dominantPoolOverride(
            descriptors: pools,
            poolReadings: poolReadings,
            options: options,
            snapshots: snapshots,
            strategy: strategy,
            thresholds: thresholds,
            now: now
        )
    }

    private struct PoolDescriptor {
        let poolID: String
        let provider: String
        let quotaGroup: String?
    }

    private static func dominantPoolOverride(
        descriptors: [PoolDescriptor],
        poolReadings: [ProviderUsageBalancePolicy.Reading],
        options: [ProviderUsageModelOption],
        snapshots: [String: ProviderQuotaSnapshot],
        strategy: ProviderUsageBalancePolicy.Strategy,
        thresholds: ProviderUsageBalancePolicy.OverrideThresholds,
        now: Date
    ) -> (provider: String, reason: ProviderUsageBalancePolicy.OverrideReason, indices: [Int])? {
        guard descriptors.count == poolReadings.count, descriptors.count >= 2 else { return nil }

        // Evaluate candidate leaders in descending score order so tie/ordering is deterministic.
        let rankedIndices = descriptors.indices.sorted { lhs, rhs in
            let lScore = ProviderUsageBalancePolicy.score(poolReadings[lhs], strategy: strategy) ?? -1
            let rScore = ProviderUsageBalancePolicy.score(poolReadings[rhs], strategy: strategy) ?? -1
            if lScore != rScore { return lScore > rScore }
            return descriptors[lhs].poolID < descriptors[rhs].poolID
        }

        for index in rankedIndices {
            let pool = descriptors[index]
            let otherIndices = poolReadings.indices.filter { $0 != index }
            let knownOtherIndices = otherIndices.filter { poolReadings[$0].known }
            // Ignore unknown pools when at least one competitor has known usage so a connected
            // provider without quota readings never suppresses an active lopsided/expiring override.
            // When all competitors are unknown, evaluate them all so only `.expiring` can trigger.
            let comparedIndices = knownOtherIndices.isEmpty ? otherIndices : knownOtherIndices
            let reasons = comparedIndices.compactMap { otherIndex in
                ProviderUsageBalancePolicy.overrideReason(
                    poolReadings[index],
                    over: poolReadings[otherIndex],
                    thresholds: thresholds
                )
            }
            guard reasons.count == comparedIndices.count else { continue }
            // Deterministic reason precedence: expiring > lopsided > limit.
            let reason: ProviderUsageBalancePolicy.OverrideReason = if reasons.contains(.expiring) {
                .expiring
            } else if reasons.contains(.lopsided) {
                .lopsided
            } else {
                .limit
            }
            let usable = options.indices.filter { position in
                let option = options[position]
                guard option.quotaPoolID == pool.poolID, option.peerClass != nil, !option.isPaidFast else { return false }
                let value = Self.reading(for: option, snapshots: snapshots, now: now)
                return !value.blocked && !value.nearLimit
            }
            if !usable.isEmpty {
                return (pool.provider, reason, usable)
            }
        }
        return nil
    }

    private static func isBetterPeer(
        lhs: (reading: ProviderUsageBalancePolicy.Reading, score: Double?, poolID: String, index: Int),
        than rhs: (reading: ProviderUsageBalancePolicy.Reading, score: Double?, poolID: String, index: Int)
    ) -> Bool {
        if lhs.reading.known != rhs.reading.known {
            return lhs.reading.known
        }
        switch (lhs.score, rhs.score) {
        case let (l?, r?) where abs(l - r) > 1e-9:
            return l > r
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        let lPace = lhs.reading.weeklySparePace ?? -1
        let rPace = rhs.reading.weeklySparePace ?? -1
        if abs(lPace - rPace) > 1e-9 { return lPace > rPace }
        let lUsed = lhs.reading.worstUsedPercent ?? 101
        let rUsed = rhs.reading.worstUsedPercent ?? 101
        if abs(lUsed - rUsed) > 1e-9 { return lUsed < rUsed }
        if lhs.poolID != rhs.poolID { return lhs.poolID < rhs.poolID }
        return lhs.index < rhs.index
    }

    private static func reading(
        for option: ProviderUsageModelOption,
        snapshots: [String: ProviderQuotaSnapshot],
        now: Date
    ) -> ProviderUsageBalancePolicy.Reading {
        ProviderUsageBalancePolicy.reading(
            snapshots[option.provider],
            now: now,
            modelAliases: option.modelAliases,
            quotaGroup: option.quotaGroup
        )
    }
}
