import Foundation
import os
@testable import RepoPromptProviderQuota
import XCTest

final class ProviderUsageBalancerTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 2_000_000_000)

    private func option(_ provider: String, peer: String? = "strong", fast: Bool = false) -> ProviderUsageModelOption {
        .init(provider: provider, peerClass: peer, modelAliases: [provider], isPaidFast: fast)
    }

    private func snapshot(_ used: Double, age: TimeInterval = 0) throws -> ProviderQuotaSnapshot {
        let reset = ISO8601DateFormatter().string(from: instant.addingTimeInterval(18000))
        return try ClaudeAccountUsageMapper.snapshot(data: Data("{\"five_hour\":{\"utilization\":\(used),\"resets_at\":\"\(reset)\"}}".utf8), account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"), observedAt: instant.addingTimeInterval(-age))
    }

    private func weeklySnapshot(_ used: Double, resetIn: TimeInterval) throws -> ProviderQuotaSnapshot {
        let reset = ISO8601DateFormatter().string(from: instant.addingTimeInterval(resetIn))
        return try ClaudeAccountUsageMapper.snapshot(data: Data("{\"seven_day\":{\"utilization\":\(used),\"resets_at\":\"\(reset)\"}}".utf8), account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"), observedAt: instant)
    }

    private func choose(
        _ balancer: ProviderUsageBalancer,
        _ selected: ProviderUsageModelOption,
        _ options: [ProviderUsageModelOption],
        strategy: ProviderUsageBalancePolicy.Strategy = .evenPace,
        onRoutingActivity: () -> Void = {}
    ) -> ProviderUsageModelOption {
        balancer.preferredPeerIndex(selected: selected, options: options, strategy: strategy, now: instant, onRoutingActivity: onRoutingActivity).map { options[$0] } ?? selected
    }

    func testOnlyChangedSnapshotsReportAnEffectiveMutation() throws {
        let balancer = ProviderUsageBalancer()
        XCTAssertFalse(balancer.update(nil, provider: "claude"))
        XCTAssertFalse(balancer.clear())
        let value = try snapshot(95)
        XCTAssertTrue(balancer.update(value, provider: "claude"))
        XCTAssertFalse(balancer.update(value, provider: "claude"))
        XCTAssertTrue(try balancer.update(snapshot(10), provider: "claude"))
        XCTAssertTrue(balancer.update(nil, provider: "claude"))
        XCTAssertFalse(balancer.update(nil, provider: "claude"))
        XCTAssertFalse(balancer.clear())
        XCTAssertTrue(balancer.update(value, provider: "claude"))
        XCTAssertTrue(balancer.clear())
    }

    func testPeerSelectionUsesReadingsAfterProfileReconciliation() throws {
        let balancer = ProviderUsageBalancer()
        let claude = option("claude"), codex = option("codex")
        let options = [claude, codex]
        try balancer.update(snapshot(95), provider: claude.provider)
        try balancer.update(snapshot(10), provider: codex.provider)
        XCTAssertEqual(choose(balancer, claude, options), codex)

        let result = choose(balancer, claude, options) {
            balancer.update(nil, provider: claude.provider)
        }
        XCTAssertEqual(result, claude, "The old profile's usage cannot switch the current decision")
    }

    func testOverrideUsesReadingsAfterProfileReconciliation() throws {
        let balancer = ProviderUsageBalancer()
        let options = [option("claude"), option("codex")]
        try balancer.update(weeklySnapshot(30, resetIn: 24 * 3600), provider: "claude")
        try balancer.update(weeklySnapshot(30, resetIn: 120 * 3600), provider: "codex")
        XCTAssertEqual(balancer.usageOverride(options: options, now: instant)?.provider, "claude")

        let override = balancer.usageOverride(options: options, now: instant) {
            balancer.clear()
        }
        XCTAssertNil(override, "A profile change invalidates the old account's expiring allowance immediately")
    }

    func testNearLimitMovesToPeerDeterministicallyForEveryStrategy() throws {
        let balancer = ProviderUsageBalancer()
        var activities = 0
        let claude = option("claude"), codex = option("codex")
        try balancer.update(snapshot(95), provider: claude.provider)
        try balancer.update(snapshot(10), provider: codex.provider)
        for strategy in ProviderUsageBalancePolicy.Strategy.allCases {
            for _ in 0 ..< 2 {
                XCTAssertEqual(choose(balancer, claude, [claude, codex], strategy: strategy) { activities += 1 }, codex)
            }
        }
        XCTAssertEqual(activities, 6, "Repeated identical inputs remain deterministic, not alternating admissions")
        balancer.clear()
        XCTAssertEqual(choose(balancer, claude, [claude, codex]), claude, "Cleared readings are unknown and attract no work")
    }

    func testRouterStartingOnCodexMovesToClaudeWhoseWeeklyAllowanceExpiresFirst() throws {
        let balancer = ProviderUsageBalancer()
        let claude = option("claude"), codex = option("codex")
        try balancer.update(weeklySnapshot(32, resetIn: 37 * 3600), provider: claude.provider)
        try balancer.update(weeklySnapshot(6, resetIn: 143 * 3600), provider: codex.provider)
        XCTAssertEqual(choose(balancer, codex, [codex, claude], strategy: .evenPace), claude)
        XCTAssertEqual(choose(balancer, codex, [codex, claude], strategy: .expiringQuota), claude)
        XCTAssertEqual(choose(balancer, codex, [codex, claude], strategy: .nearLimits), codex)
        XCTAssertEqual(choose(balancer, claude, [claude, codex], strategy: .evenPace), claude)
    }

    func testCriticalUsageOverrideOffersOnlyTheDominantProvidersUsableModels() throws {
        let balancer = ProviderUsageBalancer()
        let codexStrong = option("codex"), claudeStrong = option("claude"), claudeLight = option("claude", peer: "light")
        let options = [codexStrong, claudeStrong, option("codex", fast: true), claudeLight, option("claude", peer: nil)]
        try balancer.update(weeklySnapshot(32, resetIn: 37 * 3600), provider: "claude")
        try balancer.update(weeklySnapshot(6, resetIn: 143 * 3600), provider: "codex")
        let expiring = try XCTUnwrap(balancer.usageOverride(options: options, now: instant))
        XCTAssertEqual(expiring.provider, "claude")
        XCTAssertEqual(expiring.reason, .expiring)
        XCTAssertEqual(expiring.indices, [1, 3], "Only comparable Claude models; never Codex, paid Fast, or unbalanced options")

        // 30%/30% used, but one resets in a day and the other in five days.
        try balancer.update(weeklySnapshot(30, resetIn: 24 * 3600), provider: "claude")
        try balancer.update(weeklySnapshot(30, resetIn: 120 * 3600), provider: "codex")
        XCTAssertEqual(balancer.usageOverride(options: options, now: instant)?.provider, "claude")

        try balancer.update(weeklySnapshot(80, resetIn: 120 * 3600), provider: "claude")
        try balancer.update(weeklySnapshot(30, resetIn: 72 * 3600), provider: "codex")
        let lopsided = try XCTUnwrap(balancer.usageOverride(options: options, now: instant))
        XCTAssertEqual(lopsided.provider, "codex")
        XCTAssertEqual(lopsided.reason, .lopsided)
        XCTAssertEqual(lopsided.indices, [0], "Codex's paid Fast option is never forced")

        try balancer.update(weeklySnapshot(92, resetIn: 120 * 3600), provider: "codex")
        try balancer.update(weeklySnapshot(50, resetIn: 84 * 3600), provider: "claude")
        XCTAssertEqual(balancer.usageOverride(options: options, now: instant)?.reason, .limit)

        try balancer.update(weeklySnapshot(50, resetIn: 84 * 3600), provider: "codex")
        XCTAssertNil(balancer.usageOverride(options: options, now: instant), "Even usage stays a mix with Model Router")

        balancer.update(nil, provider: "codex")
        try balancer.update(weeklySnapshot(32, resetIn: 37 * 3600), provider: "claude")
        let unknownPeer = try XCTUnwrap(balancer.usageOverride(options: options, now: instant), "Unknown Codex usage never lets known Claude allowance expire")
        XCTAssertEqual(unknownPeer.provider, "claude")
        XCTAssertEqual(unknownPeer.reason, .expiring)
        try balancer.update(weeklySnapshot(50, resetIn: 84 * 3600), provider: "claude")
        XCTAssertNil(balancer.usageOverride(options: options, now: instant), "Without expiring allowance, unknown usage is not critical")
        balancer.update(nil, provider: "claude")
        XCTAssertNil(balancer.usageOverride(options: options, now: instant), "Unknown usage is never critical")
        XCTAssertNil(balancer.usageOverride(options: [claudeStrong, claudeLight], now: instant), "One provider has nothing to override")
    }

    func testUsageOverrideExcludesModelLimitedOptionsAndFailsOpenWhenNoneRemain() throws {
        let balancer = ProviderUsageBalancer()
        let claude = option("claude"), codex = option("codex")
        let base = try weeklySnapshot(32, resetIn: 37 * 3600), id = ProviderQuotaBucketID(rawValue: "model-limit")
        let window = ProviderQuotaWindow(key: .init(bucketID: id, nativeRole: "weekly"), percent: .init(rawValue: 95, sense: .used, declaredUpperBound: 100), windowDuration: 604_800, resetsAt: instant.addingTimeInterval(3600), observedAt: instant)
        let bucket = ProviderQuotaBucket(bucketID: id, displayLabel: nil, nativeModelAlias: "claude", scope: .nativeModelAlias("claude"), reachedType: nil, isReached: nil, planType: nil, credits: nil, spendControl: nil, windows: [window])
        balancer.update(.init(accountKey: base.accountKey, buckets: base.buckets + [bucket], facets: .empty, source: base.source, coverage: .accountWide, observedAt: instant), provider: claude.provider)
        try balancer.update(weeklySnapshot(6, resetIn: 143 * 3600), provider: codex.provider)
        XCTAssertNil(balancer.usageOverride(options: [codex, claude], now: instant))
    }

    func testUnknownAndStaleDoNotAttractWorkButKnownExhaustionCanUseUnknownPeer() throws {
        let balancer = ProviderUsageBalancer()
        let claude = option("claude"), codex = option("codex")
        for used in [10.0, 95.0] {
            try balancer.update(snapshot(used, age: 2701), provider: claude.provider)
            try balancer.update(snapshot(10), provider: codex.provider)
            XCTAssertEqual(choose(balancer, claude, [claude, codex]), claude)
        }
        balancer.update(nil, provider: codex.provider)
        try balancer.update(snapshot(95), provider: claude.provider)
        XCTAssertEqual(choose(balancer, claude, [claude, codex]), claude)
        try balancer.update(snapshot(100), provider: claude.provider)
        XCTAssertEqual(choose(balancer, claude, [claude, codex]), codex)
    }

    func testPeerClassesSingletonsPaidFastAndModelLimitsAreRespected() throws {
        let balancer = ProviderUsageBalancer()
        var activities = 0
        let claude = option("claude"), codex = option("codex")
        try balancer.update(snapshot(95), provider: claude.provider)
        try balancer.update(snapshot(5), provider: codex.provider)
        for options in [[claude], [claude, option("codex", peer: "light")], [claude, option("codex", fast: true)], [option("claude", peer: nil), codex]] {
            XCTAssertEqual(choose(balancer, options[0], options) { activities += 1 }, options[0])
        }
        XCTAssertEqual(activities, 0, "No balanceable peer means no refresh activity")
        let base = try snapshot(10), id = ProviderQuotaBucketID(rawValue: "model-limit")
        let window = ProviderQuotaWindow(key: .init(bucketID: id, nativeRole: "weekly"), percent: .init(rawValue: 100, sense: .used, declaredUpperBound: 100), windowDuration: 604_800, resetsAt: instant.addingTimeInterval(60), observedAt: instant)
        let bucket = ProviderQuotaBucket(bucketID: id, displayLabel: nil, nativeModelAlias: "codex", scope: .nativeModelAlias("codex"), reachedType: nil, isReached: nil, planType: nil, credits: nil, spendControl: nil, windows: [window])
        balancer.update(.init(accountKey: base.accountKey, buckets: base.buckets + [bucket], facets: .empty, source: base.source, coverage: .accountWide, observedAt: instant), provider: codex.provider)
        XCTAssertEqual(choose(balancer, claude, [claude, codex]), claude)
    }

    func testThreePoolsPickBestHealthyPeerAndExcludeExhaustedWithoutSingleWinnerDominance() throws {
        let balancer = ProviderUsageBalancer()
        let codex = option("codex")
        let claude = option("claude")
        let agyGemini = ProviderUsageModelOption(provider: "antigravity", peerClass: "strong", modelAliases: ["gemini-4-neon"], isPaidFast: false, quotaPoolID: "antigravity:gemini", quotaGroup: "gemini")
        let agy3p = ProviderUsageModelOption(provider: "antigravity", peerClass: "strong", modelAliases: ["claude-opus-5-5"], isPaidFast: false, quotaPoolID: "antigravity:3p", quotaGroup: "3p")

        let agyData = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"buckets":[
                {"id":"gemini-5h","window":"5h","remaining_fraction":0.90,"reset_time":"\(ISO8601DateFormatter().string(from: instant.addingTimeInterval(18000)))"},
                {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.90,"reset_time":"\(ISO8601DateFormatter().string(from: instant.addingTimeInterval(5 * 86400)))"}
            ]},
            {"buckets":[
                {"id":"3p-5h","window":"5h","remaining_fraction":0.05,"reset_time":"\(ISO8601DateFormatter().string(from: instant.addingTimeInterval(18000)))"},
                {"id":"3p-weekly","window":"weekly","remaining_fraction":0.05,"reset_time":"\(ISO8601DateFormatter().string(from: instant.addingTimeInterval(5 * 86400)))"}
            ]}
        ]}}}
        """.utf8)
        let agySnapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: agyData, at: instant))
        try balancer.update(snapshot(95), provider: "codex")
        try balancer.update(snapshot(93), provider: "claude")
        balancer.update(agySnapshot, provider: "antigravity")

        // Previously `firstIndex` stopped at Claude (93%) and refused to check Antigravity Gemini (10%).
        XCTAssertEqual(choose(balancer, codex, [codex, claude, agyGemini, agy3p]), agyGemini)
        // Cross-pool intra-Antigravity: 3P (95% used) shifts to Gemini (10% used) on the same provider!
        XCTAssertEqual(choose(balancer, agy3p, [agy3p, agyGemini]), agyGemini)

        // When Codex is 100% blocked, Claude is unknown, and Antigravity Gemini is 10% used, known healthy wins over unknown.
        try balancer.update(snapshot(100), provider: "codex")
        balancer.update(nil, provider: "claude")
        XCTAssertEqual(choose(balancer, codex, [codex, claude, agyGemini]), agyGemini)

        // 3-pool override excludes exhausted Codex while keeping BOTH healthy Claude and Antigravity Gemini.
        try balancer.update(weeklySnapshot(95, resetIn: 120 * 3600), provider: "codex")
        try balancer.update(weeklySnapshot(30, resetIn: 120 * 3600), provider: "claude")
        let excluded = try XCTUnwrap(balancer.usageOverride(options: [codex, claude, agyGemini], strategy: .evenPace, now: instant))
        XCTAssertEqual(excluded.reason, .limit)
        XCTAssertEqual(excluded.indices, [1, 2], "Both healthy pools remain available to Model Router")

        // Strategy .nearLimits never overrides on expiring/lopsided quota when all pools are below 90%.
        try balancer.update(weeklySnapshot(30, resetIn: 24 * 3600), provider: "claude")
        try balancer.update(weeklySnapshot(30, resetIn: 120 * 3600), provider: "codex")
        XCTAssertNil(balancer.usageOverride(options: [codex, claude], strategy: .nearLimits, now: instant))

        // N-pool ranking: a stale starting pool stays put against equal-pace fresh peers,
        // moves when a peer has genuinely better weekly pace, and prefers fresh over stale destinations.
        let week: TimeInterval = 604_800
        let staleStarting = try combinedSnapshot(weeklyUsed: 50, weeklyResetIn: week * 0.5, age: 50 * 60, shortUsed: 10, shortResetIn: 18000)
        let freshEqual = try combinedSnapshot(weeklyUsed: 50, weeklyResetIn: week * 0.5, age: 0, shortUsed: 0, shortResetIn: 18000)
        let freshBetter = try combinedSnapshot(weeklyUsed: 10, weeklyResetIn: week * 0.5, age: 0, shortUsed: 0, shortResetIn: 18000)
        let staleBetter = try combinedSnapshot(weeklyUsed: 10, weeklyResetIn: week * 0.5, age: 50 * 60, shortUsed: 10, shortResetIn: 18000)

        balancer.update(staleStarting, provider: "codex")
        balancer.update(freshEqual, provider: "claude")
        XCTAssertEqual(choose(balancer, codex, [codex, claude]), codex, "Stale starting pool must not be repelled at equal weekly pace")

        // With two better-weekly peers (one stale, one fresh), N-pool destination ranking picks the fresh peer.
        balancer.update(staleBetter, provider: "claude")
        balancer.update(freshBetter, provider: "antigravity")
        let agyAccountOption = option("antigravity")
        XCTAssertEqual(choose(balancer, codex, [codex, claude, agyAccountOption]), agyAccountOption, "Among eligible destinations, fresh beats stale at equal weekly pace")
    }

    func testLimitExclusionCannotDisplaceUnknownStartingPool() throws {
        let balancer = ProviderUsageBalancer()
        let options = [option("codex"), option("claude"), option("agy")]
        try balancer.update(snapshot(95), provider: "claude")
        try balancer.update(snapshot(10), provider: "agy")
        for strategy in [ProviderUsageBalancePolicy.Strategy.nearLimits, .evenPace, .expiringQuota] {
            let narrowed = balancer.usageOverride(options: options, strategy: strategy, now: instant)
            XCTAssertEqual(narrowed?.indices, [2])
            XCTAssertNil(balancer.usageOverride(options: options, strategy: strategy, selected: options[0], now: instant))
            let limited = balancer.usageOverride(options: options, strategy: strategy, selected: options[1], now: instant)
            XCTAssertEqual(limited?.indices, [2])
        }
    }

    func testStaleShortWindowCannotWinForcedWeeklyOverride() throws {
        let balancer = ProviderUsageBalancer()
        let options = [option("codex"), option("claude")]
        let stale = try combinedSnapshot(weeklyUsed: 30, weeklyResetIn: 86400, age: 46 * 60, shortUsed: 100, shortResetIn: 10800)
        let recent = try combinedSnapshot(weeklyUsed: 25, weeklyResetIn: 302_400, age: 0, shortUsed: 0, shortResetIn: 18000)
        balancer.update(stale, provider: "codex")
        balancer.update(recent, provider: "claude")
        XCTAssertNil(balancer.usageOverride(options: options, strategy: .evenPace, now: instant))
        XCTAssertNil(balancer.usageOverride(options: options, strategy: .expiringQuota, now: instant))
        try balancer.update(weeklySnapshot(30, resetIn: 86400), provider: "codex")
        XCTAssertEqual(balancer.usageOverride(options: options, now: instant)?.indices, [0])
    }

    func testLopsidedOverrideStillAppliesWhenThirdPoolUsageIsUnknown() throws {
        let balancer = ProviderUsageBalancer()
        let codex = option("codex")
        let claude = option("claude")
        let agyGemini = ProviderUsageModelOption(provider: "antigravity", peerClass: "strong", modelAliases: ["gemini-4-neon"], isPaidFast: false, quotaPoolID: "antigravity:gemini", quotaGroup: "gemini")

        // Codex has 85% unused with 5 days left (spare ~1.19); Claude has 15% unused with 5 days left (spare ~0.21); Antigravity has no reading.
        try balancer.update(weeklySnapshot(15, resetIn: 120 * 3600), provider: "codex")
        try balancer.update(weeklySnapshot(85, resetIn: 120 * 3600), provider: "claude")

        let forced = try XCTUnwrap(balancer.usageOverride(options: [codex, claude, agyGemini], strategy: .evenPace, now: instant))
        XCTAssertEqual(forced.provider, "codex")
        XCTAssertEqual(forced.reason, .lopsided)
        XCTAssertEqual(forced.indices, [0])
    }

    private func combinedSnapshot(
        weeklyUsed: Double,
        weeklyResetIn: TimeInterval,
        age: TimeInterval,
        shortUsed: Double,
        shortResetIn: TimeInterval
    ) throws -> ProviderQuotaSnapshot {
        let shortReset = ISO8601DateFormatter().string(from: instant.addingTimeInterval(shortResetIn))
        let weeklyReset = ISO8601DateFormatter().string(from: instant.addingTimeInterval(weeklyResetIn))
        let json = """
        {"five_hour":{"utilization":\(shortUsed),"resets_at":"\(shortReset)"},"seven_day":{"utilization":\(weeklyUsed),"resets_at":"\(weeklyReset)"}}
        """
        return try ClaudeAccountUsageMapper.snapshot(
            data: Data(json.utf8),
            account: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: "test"),
            observedAt: instant.addingTimeInterval(-age)
        )
    }

    func testManualOnlyServiceWithAdvisoryOptInPermitsOnlyApprovedAdvisoryReads() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let expected = try snapshot(25)
        let service = ProviderAccountQuotaService(manualOnly: true, allowsAdvisoryReads: true, read: { _ in
            reads.withLock { $0 += 1 }
            return expected
        })
        await service.setEnabled(true)
        let stream = await service.subscribe()
        await service.refreshOnForeground()
        XCTAssertEqual(reads.withLock { $0 }, 0, "Manual-only display contract keeps startup and foreground reads at zero")
        await service.refreshForAdvisory { false }
        XCTAssertEqual(reads.withLock { $0 }, 0)
        await service.refreshForAdvisory { true }
        XCTAssertEqual(reads.withLock { $0 }, 1, "Explicitly admitted advisory refresh runs")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }
}
