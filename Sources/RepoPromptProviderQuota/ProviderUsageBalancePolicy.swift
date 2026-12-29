import Foundation

/// Normalized plan depletion, never an estimate of remaining tokens or cross-provider capacity.
package enum ProviderUsageBalancePolicy {
    package enum Strategy: String, CaseIterable {
        case nearLimits, evenPace, expiringQuota
    }

    /// Maximum age for short-window (e.g. 5h) routing evidence. Aligned above Claude's and
    /// Antigravity's 30-minute advisory refresh budgets so there is no freshness dead zone.
    package static let shortWindowMaximumAge: TimeInterval = 45 * 60
    /// Maximum age for weekly routing evidence. Weekly allowance and reset time move slowly.
    package static let weeklyWindowMaximumAge: TimeInterval = 6 * 3600
    /// Minimum normalized score improvement required before switching away from the starting peer.
    package static let switchScoreHysteresis: Double = 0.04

    package struct Reading: Equatable {
        package var known = false
        package var blocked = false
        package var nearLimit = false
        /// Unused weekly allowance divided by the share of the week left before reset, using the
        /// tightest applicable weekly window. 1.0 means an even rate spends the plan exactly by reset;
        /// higher values mean allowance will expire unused unless this plan absorbs more work.
        package var weeklySparePace: Double?
        package var weeklyResetIn: TimeInterval?
        package var weeklyHeadroom: Double?
        /// Tightest applicable short-window (e.g. 5h) remaining share in `0...1`.
        package var shortRemaining: Double?
        package var shortResetIn: TimeInterval?
        package var shortSparePace: Double?
        /// True when an applicable bucket declares a short-window limit whose reading is missing,
        /// stale, or reset-elapsed so short-window headroom is currently unknown.
        package var shortWindowStale = false
        /// Highest used percent across applicable fresh windows (`0...100`).
        package var worstUsedPercent: Double?
        /// Newest applicable fresh observation timestamp.
        package var observedAt: Date?
    }

    package static func reading(
        _ snapshot: ProviderQuotaSnapshot?,
        now: Date,
        modelAliases: Set<String> = [],
        quotaGroup: String? = nil
    ) -> Reading {
        guard let snapshot, snapshot.source != .claudeSDKEvent else { return Reading() }
        var value = Reading()
        let snapshotAge = now.timeIntervalSince(snapshot.observedAt)
        let snapshotShortFresh = snapshotAge >= 0 && snapshotAge <= shortWindowMaximumAge
        var applicableBuckets: [(bucket: ProviderQuotaBucket, isPrimaryPoolScope: Bool)] = []
        for bucket in snapshot.buckets {
            switch bucket.scope {
            case .accountWide:
                applicableBuckets.append((bucket, true))
            case let .quotaGroup(group):
                guard let quotaGroup, quotaGroup == group else { continue }
                applicableBuckets.append((bucket, true))
            case let .nativeModelAlias(alias):
                guard modelAliases.contains(alias) else { continue }
                applicableBuckets.append((bucket, false))
            case .unattributed:
                continue
            }
        }
        if snapshot.facets.ordinaryUsageAllowed == false,
           snapshotShortFresh,
           !isSnapshotLimitIdentifiablyElapsed(buckets: applicableBuckets.map(\.bucket), now: now)
        {
            value.known = true
            value.blocked = true
            value.nearLimit = true
            value.observedAt = snapshot.observedAt
        }
        var sawUnavailableShortWindow = false
        for (bucket, isPrimaryPoolScope) in applicableBuckets {
            if bucket.isReached == true,
               snapshotShortFresh,
               !isBucketLimitIdentifiablyElapsed(bucket, now: now)
            {
                value.known = true
                value.blocked = true
                value.nearLimit = true
                value.observedAt = maxDate(value.observedAt, snapshot.observedAt)
            }
            if let spendControl = bucket.spendControl,
               spendControl.isReached == true,
               ProviderQuotaSnapshot.availability(for: spendControl, now: now).isFresh
            {
                let spendAge = now.timeIntervalSince(spendControl.observedAt)
                if spendAge >= 0, spendAge <= shortWindowMaximumAge {
                    value.known = true
                    value.blocked = true
                    value.nearLimit = true
                    value.observedAt = maxDate(value.observedAt, spendControl.observedAt)
                }
            }
            for window in bucket.windows {
                let duration = window.windowDuration
                    ?? (window.nativeRole == "five_hour" ? 18000 : window.nativeRole == "seven_day" ? 604_800 : nil)
                let weekly = (duration ?? 0) >= 6 * 86400
                let age = now.timeIntervalSince(window.observedAt)
                let maxAge = weekly ? weeklyWindowMaximumAge : shortWindowMaximumAge
                guard age >= 0, age <= maxAge,
                      ProviderQuotaSnapshot.availability(for: window, now: now).isFresh
                else {
                    if !weekly { sawUnavailableShortWindow = true }
                    continue
                }
                value.observedAt = maxDate(value.observedAt, window.observedAt)
                if window.isReached == true {
                    value.known = true
                    value.blocked = true
                    value.nearLimit = true
                }
                guard window.percent?.declaredUpperBound == 100,
                      let used = window.percent?.usedPercentIfDerivable,
                      used.isFinite, (0 ... 100).contains(used)
                else {
                    if !weekly { sawUnavailableShortWindow = true }
                    continue
                }
                value.known = true
                value.blocked = value.blocked || used == 100
                value.nearLimit = value.nearLimit || used >= 90
                value.worstUsedPercent = max(value.worstUsedPercent ?? 0, used)
                let remainingShare = 1 - used / 100

                if weekly {
                    if let duration, let reset = window.resetsAt {
                        let resetIn = reset.timeIntervalSince(now)
                        let remainingTime = resetIn / duration
                        guard remainingTime >= 0, remainingTime <= 1 else { continue }
                        // Forward-looking: a plan that just reset is not behind, while spare allowance that
                        // expires soon is. The floor bounds urgency in the final hours of a window.
                        let sparePace = remainingShare / max(remainingTime, 0.10)
                        value.weeklySparePace = min(value.weeklySparePace ?? .infinity, sparePace)
                        // Expiry preference uses the primary pool allowance (account-wide or matched quota group),
                        // never a narrow per-model restriction.
                        if isPrimaryPoolScope, resetIn < (value.weeklyResetIn ?? .infinity) {
                            value.weeklyResetIn = resetIn
                            value.weeklyHeadroom = 100 - used
                        }
                    } else {
                        // Untouched buckets (e.g. Antigravity epoch reset sentinels) report valid headroom
                        // without a reset time. Score them at neutral full-window pace (remainingTime = 1.0)
                        // without inventing expiry urgency.
                        value.weeklySparePace = min(value.weeklySparePace ?? .infinity, remainingShare)
                        if isPrimaryPoolScope, value.weeklyResetIn == nil {
                            value.weeklyHeadroom = min(value.weeklyHeadroom ?? .infinity, 100 - used)
                        }
                    }
                } else {
                    value.shortRemaining = min(value.shortRemaining ?? .infinity, remainingShare)
                    if let duration, let reset = window.resetsAt {
                        let resetIn = reset.timeIntervalSince(now)
                        let remainingTime = resetIn / duration
                        if remainingTime >= 0, remainingTime <= 1 {
                            let shortPace = remainingShare / max(remainingTime, 0.10)
                            value.shortSparePace = min(value.shortSparePace ?? .infinity, shortPace)
                            value.shortResetIn = min(value.shortResetIn ?? .infinity, resetIn)
                        }
                    }
                }
            }
        }
        value.shortWindowStale = sawUnavailableShortWindow
        return value
    }

    /// Bounded, transitive desirability score in `[0, 1]` for comparing healthy quota pools.
    /// Higher values indicate more available headroom / stronger reason to absorb work.
    ///
    /// Both weekly spare pace and short-window (5h) pressure map onto the same `q / (1 + q)` scale
    /// where `0.5` represents exact on-pace consumption, `< 0.5` is tight/behind, and `> 0.5` is spare.
    ///
    /// By default (`penalizeStaleShortWindow == true`, used for candidate destinations and ranking),
    /// a pool whose short window is stale is scored conservatively (`0.65 * w`) so stale data never
    /// attracts work. When evaluating a starting pool in `preferPeer`, `penalizeStaleShortWindow` is
    /// `false` so stale data does not repel work off an otherwise equal or better starting pool.
    package static func score(
        _ reading: Reading,
        strategy: Strategy,
        penalizeStaleShortWindow: Bool = true
    ) -> Double? {
        guard reading.known, !reading.blocked else { return nil }
        let weeklyScore: Double? = reading.weeklySparePace.map { pace in
            max(0, pace) / (1 + max(0, pace))
        }
        let shortScore: Double? = reading.shortRemaining.map { remaining in
            let paceComponent = reading.shortSparePace.map { max(0, $0) / (1 + max(0, $0)) }
                ?? (max(0, remaining) / (1 + max(0, remaining)))
            // Smooth reserve penalty once short-window remaining drops below 30% (>70% used),
            // so a provider at 85% 5h usage yields before hitting the 90% hard cliff.
            let reserveComponent = min(1.0, max(0, remaining) / 0.30)
            return min(paceComponent, reserveComponent)
        }

        let baseScore: Double
        switch (weeklyScore, shortScore) {
        case let (w?, _) where reading.shortWindowStale:
            if penalizeStaleShortWindow {
                // Destination scoring: never allow stale short-window data to attract work over a
                // pool with a healthy short window (`0.65 * w < 0.65 * w + 0.35 * effectiveShort`).
                baseScore = 0.65 * w
            } else {
                // Origin scoring: treat a stale short window neutrally (untouched 5h parity:
                // `w` for `w >= 0.5`, `0.65 * w + 0.35 * 0.5` for `w < 0.5`) so aging alone
                // never repels work off the starting pool. Always `>= 0.65 * w`, preserving acyclicity.
                baseScore = 0.65 * w + 0.35 * max(0.5, w)
            }
        case let (w?, s?):
            // Continuous, monotonic blend of weekly pace (65%) and short-window health (35%):
            // an unpressured short window (`s >= 0.5`) never drags strong weekly spare pace below `w`,
            // while pressured short windows (`s < 0.5`) smoothly pull the score down toward `0.65 * w`.
            let effectiveShort = s <= 0.5 ? s * max(1.0, 2.0 * w) : max(s, w)
            baseScore = 0.65 * w + 0.35 * effectiveShort
        case let (w?, nil):
            // Genuinely weekly-only pool (no short window declared): stays usable at `w` without
            // outscoring an unpressured 5h+weekly pool at the same weekly pace.
            baseScore = w
        case let (nil, s?):
            // Short-only reading where another applicable short window was stale: penalize as a
            // destination so partly stale short-window evidence cannot attract work over healthy pools.
            baseScore = reading.shortWindowStale && penalizeStaleShortWindow ? 0.65 * s : s
        case (nil, nil):
            return nil
        }

        guard strategy == .expiringQuota,
              !reading.nearLimit,
              !penalizeStaleShortWindow || !reading.shortWindowStale,
              let resetIn = reading.weeklyResetIn,
              resetIn < 48 * 3600,
              let headroom = reading.weeklyHeadroom,
              headroom >= 20,
              (reading.shortRemaining ?? 1.0) >= 0.25
        else { return baseScore }

        let urgency = max(0, min(1, 1 - resetIn / (48 * 3600)))
        let expiryBonus = (headroom / 100) * urgency
        // Strictly additive, bounded lift so entering the expiring guard can never reduce score.
        return baseScore + (1 - baseScore) * 0.20 * expiryBonus
    }

    /// Why one pool is critical enough to narrow mixed routing.
    package enum OverrideReason: String {
        /// Another pool is exhausted or at least 90% used.
        case limit
        /// Significant unused weekly allowance resets soon.
        case expiring
        /// Unused allowance per remaining time is far higher than the other pool's.
        case lopsided
    }

    package struct OverrideThresholds: Equatable {
        package var expiringWithin: TimeInterval = 48 * 3600
        /// Percent of the weekly allowance still unused.
        package var expiringMinimumUnused: Double = 25
        package var lopsidedRatio: Double = 1.75
        package var lopsidedMinimumGap: Double = 0.5
        package static let standard = Self()
    }

    /// Whether `candidate` has significant unused weekly allowance resetting soon while remaining healthy.
    package static func isExpiringSoon(
        _ candidate: Reading,
        thresholds: OverrideThresholds = .standard
    ) -> Bool {
        candidate.known && !candidate.blocked && !candidate.nearLimit
            && !candidate.shortWindowStale
            && (candidate.shortRemaining ?? 1.0) >= 0.25
            && (candidate.weeklyResetIn ?? .infinity) <= thresholds.expiringWithin
            && (candidate.weeklyHeadroom ?? 0) >= thresholds.expiringMinimumUnused
    }

    /// Whether `candidate` should receive all work instead of `other`. The candidate's own reading must
    /// be known. Significant allowance about to expire wins even when the other plan's usage is unknown:
    /// unknown usage is never a reason to let known allowance expire unused.
    package static func overrideReason(
        _ candidate: Reading,
        over other: Reading,
        thresholds: OverrideThresholds = .standard
    ) -> OverrideReason? {
        guard candidate.known, !candidate.blocked, !candidate.nearLimit else { return nil }
        if other.blocked || (other.known && other.nearLimit) { return .limit }
        let expiringSoon = isExpiringSoon(candidate, thresholds: thresholds)
        guard other.known, let spare = candidate.weeklySparePace, let otherSpare = other.weeklySparePace else {
            return expiringSoon ? .expiring : nil
        }
        if expiringSoon, spare - otherSpare >= 0.15 { return .expiring }
        if spare >= otherSpare * thresholds.lopsidedRatio, spare - otherSpare >= thresholds.lopsidedMinimumGap { return .lopsided }
        return nil
    }

    /// Identical inputs always yield the same decision. Unknown/stale readings do not attract work,
    /// and scoring is transitive so A and B can never mutually prefer one another.
    package static func preferPeer(base: Reading, peer: Reading, strategy: Strategy) -> Bool {
        guard !peer.nearLimit, !peer.blocked else { return false }
        if base.blocked { return true }
        if base.nearLimit { return peer.known }
        switch strategy {
        case .nearLimits:
            return false
        case .expiringQuota:
            // Known expiring weekly allowance should not expire unused just because the starting
            // provider's usage is currently unknown or stale.
            if !base.known, isExpiringSoon(peer) { return true }
            fallthrough
        case .evenPace:
            guard base.known, peer.known,
                  let origin = score(base, strategy: strategy, penalizeStaleShortWindow: false),
                  let destination = score(peer, strategy: strategy, penalizeStaleShortWindow: true) else { return false }
            return destination - origin >= switchScoreHysteresis
        }
    }

    private static func isExhaustedWindow(_ window: ProviderQuotaWindow) -> Bool {
        if window.isReached == true { return true }
        if window.percent?.declaredUpperBound == 100,
           let used = window.percent?.usedPercentIfDerivable,
           used.isFinite, used >= 100
        {
            return true
        }
        return false
    }

    /// Returns `true` only when the window(s) that caused `bucket.isReached` can be positively
    /// identified as having passed `resetsAt`. Ambiguous or windowless buckets stay blocked until stale.
    private static func isBucketLimitIdentifiablyElapsed(
        _ bucket: ProviderQuotaBucket,
        now: Date
    ) -> Bool {
        guard !bucket.windows.isEmpty else { return false }
        let exhaustedWindows = bucket.windows.filter(isExhaustedWindow)
        if !exhaustedWindows.isEmpty {
            return exhaustedWindows.allSatisfy { ($0.resetsAt ?? .distantFuture) <= now }
        }
        return bucket.windows.allSatisfy { ($0.resetsAt ?? .distantFuture) <= now }
    }

    /// Returns `true` only when `ordinaryUsageAllowed == false` can be attributed to exhausted
    /// window(s) or spend control(s) whose reset times have all passed.
    private static func isSnapshotLimitIdentifiablyElapsed(
        buckets: [ProviderQuotaBucket],
        now: Date
    ) -> Bool {
        guard !buckets.isEmpty else { return false }
        if buckets.contains(where: { $0.isReached == true && !isBucketLimitIdentifiablyElapsed($0, now: now) }) {
            return false
        }
        let reachedSpendControls = buckets.compactMap(\.spendControl).filter { $0.isReached == true }
        if reachedSpendControls.contains(where: { ($0.resetsAt ?? .distantFuture) > now }) {
            return false
        }
        let allWindows = buckets.flatMap(\.windows)
        let exhaustedWindows = allWindows.filter(isExhaustedWindow)
        if !exhaustedWindows.isEmpty {
            return exhaustedWindows.allSatisfy { ($0.resetsAt ?? .distantFuture) <= now }
        }
        if !reachedSpendControls.isEmpty {
            return true
        }
        return !allWindows.isEmpty && allWindows.allSatisfy { ($0.resetsAt ?? .distantFuture) <= now }
    }

    private static func maxDate(_ lhs: Date?, _ rhs: Date) -> Date {
        guard let lhs else { return rhs }
        return max(lhs, rhs)
    }
}
