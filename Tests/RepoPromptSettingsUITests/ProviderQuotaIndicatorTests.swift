import Foundation
import RepoPromptProviderQuota
@testable import RepoPromptSettingsUI
import XCTest

final class ProviderQuotaIndicatorTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 2_000_000_000)
    private func snapshot(_ percent: Double?) throws -> ProviderQuotaSnapshot {
        try ClaudeAccountUsageMapper.snapshot(
            data: Data("{\"five_hour\":{\"utilization\":\(percent.map(String.init(describing:)) ?? "null"),\"resets_at\":null}}".utf8),
            account: .init(lineage: .anthropicFirstParty, opaqueAccountID: "fixture"),
            observedAt: date
        )
    }

    func testIndicatorRoundsBeforeEqualityAndSeparatesUnknownZeroAndStale() throws {
        XCTAssertNil(try ProviderQuotaIndicatorState.project(snapshot(nil), now: date))
        XCTAssertEqual(try ProviderQuotaIndicatorState.project(snapshot(0), now: date)?.usedPercent, 0)
        XCTAssertEqual(
            try ProviderQuotaIndicatorState.project(snapshot(41.6), now: date),
            try ProviderQuotaIndicatorState.project(snapshot(41.7), now: date)
        )
        XCTAssertNotNil(try ProviderQuotaIndicatorState.project(snapshot(42), now: date.addingTimeInterval(901)), "normal refresh latency must not hide available usage")
        XCTAssertEqual(try ProviderQuotaIndicatorState.project(snapshot(42), now: date.addingTimeInterval(901))?.freshness, .fresh)
        let aged = try ProviderQuotaIndicatorState.project(snapshot(42), now: date.addingTimeInterval(4501))
        XCTAssertEqual(aged?.usedPercent, 42, "an aged reading keeps its figure instead of disappearing")
        XCTAssertEqual(aged?.freshness, .stale)
        XCTAssertEqual(aged?.observedAt?.timeIntervalSince1970 ?? 0, date.timeIntervalSince1970, accuracy: 60, "observation time is minute-rounded")
    }

    func testCodexReportedPercentageAppearsInTheSameIndicator() throws {
        let delta = try XCTUnwrap(CodexProviderQuotaMapper.mapReadResponse(["rateLimits": ["secondary": ["usedPercent": 4, "windowDurationMins": 10080]]], fallbackAccountID: "fixture", observedAt: date))
        guard case let .merged(snapshot) = ProviderQuotaMerge.apply(delta, to: nil) else { return XCTFail("missing account snapshot") }
        XCTAssertEqual(ProviderQuotaIndicatorState.project(snapshot, now: date)?.usedPercent, 4)
    }

    func testModelScopedAndAnonymousReadingsDoNotBecomeAccountWidePills() throws {
        let scoped = try ClaudeAccountUsageMapper.snapshot(
            data: Data(#"{"seven_day_sonnet":{"utilization":80}}"#.utf8),
            account: .init(lineage: .anthropicFirstParty, opaqueAccountID: "fixture"),
            observedAt: date
        )
        XCTAssertNil(ProviderQuotaIndicatorState.project(scoped, now: date))
        let sdk = ClaudeProviderQuotaMapper.delta(from: .init(status: .allowed, resetsAt: nil, rateLimitType: "five_hour", utilization: 0.8), observedAt: date)
        guard let sdk, case let .merged(anonymous) = ProviderQuotaMerge.apply(sdk, to: nil) else { return XCTFail("missing SDK telemetry") }
        XCTAssertNil(ProviderQuotaIndicatorState.project(anonymous, now: date))
    }

    func testExplicitBucketProjectionReadsAntigravityGroupsWithoutChangingAccountWideDefault() throws {
        let formatter = ISO8601DateFormatter()
        let weeklyReset = formatter.string(from: date.addingTimeInterval(300_000))
        let fiveHourReset = formatter.string(from: date.addingTimeInterval(14400))
        let data = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.824,"reset_time":"\(weeklyReset)"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.99,"reset_time":"\(fiveHourReset)"},
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1.0},
            {"id":"3p-5h","window":"5h","remaining_fraction":1.0}
        ]}]}}}
        """.utf8)
        let snapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: data, at: date))

        XCTAssertNil(
            ProviderQuotaIndicatorState.project(snapshot, now: date),
            "Default account-wide projection must still exclude unattributed buckets"
        )

        let gemini = try XCTUnwrap(ProviderQuotaIndicatorState.project(
            snapshot,
            now: date,
            bucketID: AntigravityUsageGroup.gemini.bucketID
        ))
        XCTAssertEqual(gemini.usedPercent, 18)
        XCTAssertEqual(gemini.shortWindowPercent, 1)
        XCTAssertEqual(gemini.freshness, .fresh)

        let thirdParty = try XCTUnwrap(ProviderQuotaIndicatorState.project(
            snapshot,
            now: date,
            bucketID: AntigravityUsageGroup.thirdParty.bucketID
        ))
        XCTAssertEqual(thirdParty.usedPercent, 0)
        XCTAssertEqual(thirdParty.shortWindowPercent, 0)
        XCTAssertEqual(thirdParty.freshness, .fresh)

        XCTAssertNil(ProviderQuotaIndicatorState.project(
            snapshot,
            now: date,
            bucketID: ProviderQuotaBucketID(rawValue: "agy.group.missing", isSynthesized: true)
        ))
    }

    @MainActor
    func testMasterOffDoesNotSubscribeEvenWithAcquisitionEnabledAndVisibleSurface() async {
        let source = CountedSource()
        let store = ProviderQuotaUIStore(service: source, settingsProvider: { true }, presentationProvider: { false })
        store.activate()
        store.refresh()
        await Task.yield()
        let subscriptions = await source.subscriptions
        let reads = await source.reads
        XCTAssertEqual(subscriptions, 0)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(store.state, .hidden)
        XCTAssertNil(store.indicatorState)
        store.deactivate()
    }

    private actor CountedSource: ProviderQuotaObserving {
        var subscriptions = 0
        var reads = 0
        func setEnabled(_: Bool) {}
        func setAppActive(_: Bool) {}
        func subscribe(_: ProviderUsageDemand) -> AsyncStream<ProviderUsageUpdate> {
            subscriptions += 1
            return AsyncStream { $0.finish() }
        }

        func refresh(_: ProviderUsageRefreshTrigger) {
            reads += 1
        }

        func latestSnapshot() -> ProviderQuotaSnapshot? {
            nil
        }
    }
}
