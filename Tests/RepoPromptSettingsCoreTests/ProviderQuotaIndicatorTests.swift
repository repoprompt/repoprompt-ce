import Foundation
import Observation
import os
import RepoPromptProviderQuota
@testable import RepoPromptSettingsCore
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

    @MainActor
    func testMasterOffDoesNotSubscribeEvenWithAcquisitionEnabledAndVisibleSurface() async {
        let source = CountedSource()
        let store = ProviderQuotaUIStore(service: source, settingsProvider: { true }, presentationProvider: { false })
        store.activate()
        store.refresh()
        store.refreshOnForeground()
        await Task.yield()
        let subscriptions = await source.subscriptions
        let reads = await source.reads
        XCTAssertEqual(subscriptions, 0)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(store.state, .hidden)
        XCTAssertNil(store.indicatorState)
        store.deactivate()
    }

    @MainActor
    func testIndicatorObservationTracksIndicatorChangesWithoutDuplicatedCombineSubscription() async throws {
        let source = ControlledSource()
        let store = ProviderQuotaUIStore(
            service: source,
            settingsProvider: { true },
            now: { self.date },
            freshnessInterval: 0
        )
        let indicator = ProviderQuotaIndicatorStore(store: store)
        let surfaceID = UUID()
        indicator.activate(surfaceID: surfaceID)
        defer { indicator.deactivate(surfaceID: surfaceID) }
        await source.waitForSubscriber()

        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = indicator.state
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }

        // First loaded reading transitions indicator.state from nil to 42% -> invalidates indicator observers.
        try await source.emit(.loaded(snapshot(42)))
        for _ in 0 ..< 50 where indicator.state?.usedPercent != 42 {
            await Task.yield()
        }
        XCTAssertEqual(indicator.state?.usedPercent, 42)
        XCTAssertEqual(invalidations.withLock { $0 }, 1)

        // Identical rounded reading (42.2 rounds to 42) must not invalidate indicator observers.
        withObservationTracking {
            _ = indicator.state
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        try await source.emit(.loaded(snapshot(42.2)))
        await Task.yield()
        XCTAssertEqual(invalidations.withLock { $0 }, 1)

        // Distinct percentage (55%) invalidates indicator observers again.
        try await source.emit(.loaded(snapshot(55)))
        for _ in 0 ..< 50 where indicator.state?.usedPercent != 55 {
            await Task.yield()
        }
        XCTAssertEqual(indicator.state?.usedPercent, 55)
        XCTAssertEqual(invalidations.withLock { $0 }, 2)
    }

    private actor ControlledSource: ProviderQuotaObserving {
        private var continuation: AsyncStream<ProviderQuotaStatus>.Continuation?
        private var subscribedWaiters: [CheckedContinuation<Void, Never>] = []

        func setEnabled(_: Bool) {}

        func subscribe() -> AsyncStream<ProviderQuotaStatus> {
            AsyncStream { continuation in
                self.continuation = continuation
                let waiters = self.subscribedWaiters
                self.subscribedWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        func waitForSubscriber() async {
            if continuation != nil { return }
            await withCheckedContinuation { subscribedWaiters.append($0) }
        }

        func emit(_ status: ProviderQuotaStatus) {
            continuation?.yield(status)
        }

        func refreshNow() {}
        func refreshOnForeground() {}
    }

    private actor CountedSource: ProviderQuotaObserving {
        var subscriptions = 0
        var reads = 0
        func setEnabled(_ enabled: Bool) {}
        func subscribe() -> AsyncStream<ProviderQuotaStatus> {
            subscriptions += 1
            return AsyncStream { $0.finish() }
        }

        func refreshNow() {
            reads += 1
        }

        func refreshOnForeground() {
            reads += 1
        }
    }
}
