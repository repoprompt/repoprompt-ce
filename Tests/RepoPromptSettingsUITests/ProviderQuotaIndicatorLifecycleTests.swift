import Foundation
import Observation
@testable import RepoPromptProviderQuota
@testable import RepoPromptSettingsUI
import XCTest

/// Sticky usage indicator and stale-triggered refresh, end to end through the MainActor store.
///
/// Contract: once the pill has a value it stays visible; aging, refreshing, failed reads and
/// account changes change its *state*, never its presence. Only display-off / source-off hide it.
@MainActor
final class ProviderQuotaIndicatorLifecycleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Sticky display

    func testPillObservesRoundedChangesIndependentlyOfUsageDetails() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        let indicator = ProviderQuotaIndicatorStore(store: store)
        let changes = IndicatorChanges(indicator)
        let surfaceID = UUID()
        indicator.activate(surfaceID: surfaceID)
        defer { indicator.deactivate(surfaceID: surfaceID) }

        await source.emit(.loaded(fiveHourSnapshot(used: 42, observedAt: start, resetsAt: nil)))
        let shown = await waitUntil { indicator.state?.usedPercent == 42 }
        XCTAssertTrue(shown)
        XCTAssertEqual(changes.previousStates, [nil])

        // Wait for the detailed projection to consume 42.2 before checking the rounded pill.
        let fractional = fiveHourSnapshot(used: 42.2, observedAt: start, resetsAt: nil)
        let details = ProviderQuotaPresenter.viewState(for: .loaded(fractional), now: start)
        XCTAssertNotEqual(store.state, details)
        await source.emit(.loaded(fractional))
        let updated = await waitUntil { store.state == details }
        XCTAssertTrue(updated)
        XCTAssertEqual(indicator.state?.usedPercent, 42)
        XCTAssertEqual(changes.previousStates, [nil])

        await source.emit(.loaded(fiveHourSnapshot(used: 55, observedAt: start, resetsAt: nil)))
        let changed = await waitUntil { indicator.state?.usedPercent == 55 }
        XCTAssertTrue(changed)
        XCTAssertEqual(changes.previousStates.map { $0?.usedPercent }, [nil, 42])
    }

    func testIndicatorStaysVisibleAndStaleMarkedPastTheStaleHorizon() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        store.activate()
        await source.emit(.loaded(fiveHourSnapshot(used: 42, observedAt: start, resetsAt: start.addingTimeInterval(4 * 3600))))
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        // A 5-hour window's horizon is 75 minutes; two hours later the reading is aged.
        clock.advance(by: 2 * 3600)
        store.revalidateFreshness()
        let aged = await waitUntil { store.indicatorState?.freshness == .stale }
        XCTAssertTrue(aged)

        let state = store.indicatorState
        XCTAssertNotNil(state, "an aged reading must stay visible rather than vanish")
        XCTAssertEqual(state?.usedPercent, 42)
        XCTAssertEqual(state?.freshness, .stale)
        XCTAssertEqual(state?.observedAt?.timeIntervalSince1970 ?? 0, start.timeIntervalSince1970, accuracy: 60)
        store.deactivate()
    }

    func testResetPassedReadingStaysVisibleWithResetPassedState() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        store.activate()
        await source.emit(.loaded(fiveHourSnapshot(used: 80, observedAt: start, resetsAt: start.addingTimeInterval(3600))))
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        clock.advance(by: 90 * 60)
        store.revalidateFreshness()
        let resetPassed = await waitUntil { store.indicatorState?.freshness == .resetPassed }
        XCTAssertTrue(resetPassed)

        XCTAssertNotNil(store.indicatorState, "a passed reset keeps the last value visible")
        XCTAssertEqual(store.indicatorState?.usedPercent, 80)
        XCTAssertEqual(store.indicatorState?.freshness, .resetPassed)
        store.deactivate()
    }

    func testFailedReadKeepsLastValueWithFailedState() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        store.activate()
        let snapshot = fiveHourSnapshot(used: 42, observedAt: start, resetsAt: start.addingTimeInterval(4 * 3600))
        await source.emit(.loaded(snapshot))
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        await source.emit(.failed(reason: "Usage limits are not available right now.", previous: snapshot))
        let failed = await waitUntil { store.indicatorState?.refreshFailed == true }

        XCTAssertTrue(failed)
        XCTAssertEqual(store.indicatorState?.usedPercent, 42, "a failed refresh keeps the previous figure")
        store.deactivate()
    }

    func testAccountChangeShowsNeutralUnavailableInsteadOfRemovingThePill() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        store.activate()
        await source.emit(.loaded(fiveHourSnapshot(used: 42, observedAt: start, resetsAt: nil)))
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        // Account switch / sign-out: the service discards the snapshot and republishes idle.
        await source.emit(.idle)
        let neutral = await waitUntil { store.indicatorState?.freshness == .unavailable }

        XCTAssertTrue(neutral)
        XCTAssertNotNil(store.indicatorState, "the pill stays in place")
        XCTAssertNil(store.indicatorState?.usedPercent, "the prior account's figure is not shown")

        // A failed read without a previous snapshot (sign-in required) is also neutral.
        await source.emit(.failed(reason: "Sign in", previous: nil))
        await settle()
        XCTAssertEqual(store.indicatorState?.freshness, .unavailable)
        XCTAssertNil(store.indicatorState?.usedPercent)
        store.deactivate()
    }

    func testNothingRendersBeforeTheFirstValue() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        store.activate()
        await source.emit(.loading)
        await source.emit(.idle)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(store.indicatorState, "with no value ever observed there is nothing to keep")
        store.deactivate()
    }

    func testTurningTheDisplayOffHidesTheIndicator() async {
        let clock = MutableClock(start)
        let source = ScriptedSource()
        let store = makeStore(source: source, clock: clock)
        store.activate()
        await source.emit(.loaded(fiveHourSnapshot(used: 42, observedAt: start, resetsAt: nil)))
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        store.setPresentationEnabled(false)
        XCTAssertNil(store.indicatorState, "display off is a hide reason")

        store.setPresentationEnabled(true)
        await source.emit(.loaded(fiveHourSnapshot(used: 43, observedAt: start, resetsAt: nil)))
        let reshown = await waitUntil { store.indicatorState?.usedPercent == 43 }
        XCTAssertTrue(reshown, "display back on shows the current value")
        store.setEnabled(false)
        XCTAssertNil(store.indicatorState, "source off is a hide reason")
        store.deactivate()
    }

    // MARK: - Service-driven automatic refresh

    func testDisplayCadenceRefreshesOncePerAutomaticGap() async {
        let clock = MutableClock(start)
        let reader = Reader(clock: clock, age: 3 * 3600)
        let (store, service) = await makeLiveStore(reader: reader, clock: clock)
        store.activate()
        let primed = await waitUntil { await reader.count == 1 }
        XCTAssertTrue(primed, "the startup read happens once")
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        // Aged immediately, but inside Claude's 5-minute automatic minimum gap.
        clock.advance(by: 4 * 60)
        await settle()
        var count = await reader.count
        XCTAssertEqual(count, 1, "inside the automatic gap the display cadence issues no read")

        // Past the 5-minute automatic gap: the service's off-main loop admits one read.
        clock.advance(by: 2 * 60)
        let refreshed = await waitUntil { await reader.count == 2 }
        XCTAssertTrue(refreshed, "past the gap the off-main cadence refreshes automatically")

        // Repeated ticks inside the next 5 minutes issue nothing.
        clock.advance(by: 4 * 60)
        await settle()
        count = await reader.count
        XCTAssertEqual(count, 2, "no second read inside the automatic gap")

        clock.advance(by: 2 * 60)
        let again = await waitUntil { await reader.count == 3 }
        XCTAssertTrue(again)
        store.deactivate()
        await service.shutdown()
    }

    func testFailureBackoffAndInFlightReadSuppressAutomaticRefresh() async {
        let clock = MutableClock(start)
        let reader = Reader(clock: clock, age: 3 * 3600)
        var policy = ProviderUsageRefreshPolicy.claudeCLI
        policy.automaticMinimumGap = 30
        policy.displayMaximumAge = 30
        let (store, service) = await makeLiveStore(reader: reader, clock: clock, policy: policy)
        store.activate()
        let primed = await waitUntil { await reader.count == 1 }
        XCTAssertTrue(primed)
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        await reader.setMode(.fail)
        clock.advance(by: 31)
        let failedRead = await waitUntil { await reader.count == 2 }
        XCTAssertTrue(failedRead)
        let failedState = await waitUntil { store.indicatorState?.refreshFailed == true }
        XCTAssertTrue(failedState)
        XCTAssertEqual(store.indicatorState?.usedPercent, 42, "a failed refresh keeps the figure")

        // First failure backs off 60s; the 30s gap alone would admit a read.
        clock.advance(by: 45)
        await settle()
        var count = await reader.count
        XCTAssertEqual(count, 2, "failure backoff suppresses the automatic read")

        await reader.setMode(.succeed)
        clock.advance(by: 20)
        let recovered = await waitUntil { await reader.count == 3 }
        XCTAssertTrue(recovered, "after backoff the automatic read resumes")
        let cleared = await waitUntil { store.indicatorState?.refreshFailed == false }
        XCTAssertTrue(cleared, "a successful read clears the failed state")

        await reader.setMode(.hold)
        clock.advance(by: 31)
        let held = await waitUntil { await reader.count == 4 }
        XCTAssertTrue(held, "the next tick admits one read")
        let updating = await waitUntil { store.indicatorState?.isUpdating == true }
        XCTAssertTrue(updating, "an admitted read shows updating in place")
        var coalesced: [Task<Void, Never>] = []
        for _ in 0 ..< 3 {
            clock.advance(by: 31)
            coalesced.append(Task { await service.refresh(.foreground) })
        }
        await settle()
        count = await reader.count
        XCTAssertEqual(count, 4, "an in-flight read is never duplicated")
        await reader.release()
        for task in coalesced {
            await task.value
        }
        let done = await waitUntil { store.indicatorState?.isUpdating == false }
        XCTAssertTrue(done)
        store.deactivate()
        await service.shutdown()
    }

    func testBecomingActiveRefreshesOnlyAReadingOlderThanTheDisplayAge() async {
        let clock = MutableClock(start)
        let reader = Reader(clock: clock, age: 0)
        let (store, service) = await makeLiveStore(reader: reader, clock: clock, fastCadence: false)
        store.activate()
        let primed = await waitUntil { await reader.count == 1 }
        XCTAssertTrue(primed)
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        await service.setAppActive(false)
        clock.advance(by: 4 * 60)
        await service.setAppActive(true)
        await settle()
        var count = await reader.count
        XCTAssertEqual(count, 1, "a fresh reading spends no read on foreground")

        await service.setAppActive(false)
        clock.advance(by: 11 * 60)
        await service.setAppActive(true)
        let refreshed = await waitUntil { await reader.count == 2 }
        XCTAssertTrue(refreshed, "a reading past displayMaximumAge refreshes on foreground")
        count = await reader.count
        XCTAssertEqual(count, 2)
        store.deactivate()
        await service.shutdown()
    }

    func testAutomaticRefreshUpdatesInPlaceWithoutHidingThePill() async {
        let clock = MutableClock(start)
        let reader = Reader(clock: clock, age: 0)
        let (store, service) = await makeLiveStore(reader: reader, clock: clock)
        store.activate()
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        let changes = IndicatorChanges(ProviderQuotaIndicatorStore(store: store))
        await reader.setPercent(55)
        await reader.setMode(.hold)
        // Past Claude's 10-minute display age (far below the 75-minute window horizon).
        clock.advance(by: 11 * 60)
        let updating = await waitUntil { store.indicatorState?.isUpdating == true }
        XCTAssertTrue(updating, "automatic refresh shows updating in place")
        await reader.setMode(.succeed)
        await reader.release()

        let refreshed = await waitUntil {
            store.indicatorState?.usedPercent == 55 && store.indicatorState?.isUpdating == false
        }

        XCTAssertTrue(refreshed, "the reading is replaced in place")
        XCTAssertEqual(store.indicatorState?.freshness, .fresh)
        XCTAssertTrue(changes.previousStates.contains { $0?.isUpdating == true })
        XCTAssertFalse(changes.previousStates.contains(nil), "the pill never disappears during a refresh cycle")
        store.deactivate()
        await service.shutdown()
    }

    // MARK: - Manual refresh (Settings button / pill context menu)

    func testManualRefreshBypassesAutomaticThrottleAndCoalesces() async {
        let clock = MutableClock(start)
        let reader = Reader(clock: clock, age: 3 * 3600)
        let (store, service) = await makeLiveStore(reader: reader, clock: clock)
        store.activate()
        let primed = await waitUntil { await reader.count == 1 }
        XCTAssertTrue(primed)
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        clock.advance(by: 2 * 60)
        await settle()
        var count = await reader.count
        XCTAssertEqual(count, 1, "the automatic gap still holds")

        store.refresh()
        let manual = await waitUntil { await reader.count == 2 }
        XCTAssertTrue(manual, "a user refresh is not subject to the automatic gap")
        let manualDone = await waitUntil { !store.isRefreshing }
        XCTAssertTrue(manualDone)

        await reader.setMode(.hold)
        clock.advance(by: 2 * 60)
        store.refresh()
        XCTAssertEqual(store.indicatorState?.isUpdating, true, "manual refresh shows updating in place")
        store.refresh()
        let direct = Task { await service.refresh(.manual) }
        await settle()
        count = await reader.count
        XCTAssertEqual(count, 3, "one read at a time")
        XCTAssertNotNil(store.indicatorState)
        await reader.release()
        await direct.value
        let released = await waitUntil { !store.isRefreshing }
        XCTAssertTrue(released)
        count = await reader.count
        XCTAssertEqual(count, 3)
        store.deactivate()
        await service.shutdown()
    }

    // MARK: - Claude SDK display overlay

    func testSDKOverlayRefreshesTheDisplayOnlyWhenConsented() async throws {
        let clock = MutableClock(start)
        let reader = Reader(clock: clock, age: 0)
        let (store, service) = await makeLiveStore(reader: reader, clock: clock, fastCadence: false)
        store.setDisplayOverlayAllowed(true)
        store.activate()
        let shown = await waitUntil { store.indicatorState != nil }
        XCTAssertTrue(shown)

        clock.advance(by: 2 * 3600)
        try store.applyDisplayOverlay(sdkSnapshot(utilization: 0.61, observedAt: clock.now, profile: "profile"))
        let overlaid = await waitUntil { store.indicatorState?.usedPercent == 61 }
        XCTAssertTrue(overlaid, "a newer same-profile SDK reading updates the pill")
        XCTAssertEqual(store.indicatorState?.freshness, .fresh)

        let latest = await service.latestSnapshot()
        XCTAssertEqual(latest?.buckets.first?.window(role: "five_hour")?.percent?.rawValue, 42, "the service snapshot is untouched")
        XCTAssertFalse(ProviderUsageBalancePolicy.reading(latest, now: clock.now).known, "balancing still sees a stale, unknown reading")

        try store.applyDisplayOverlay(sdkSnapshot(utilization: 0.99, observedAt: clock.now.addingTimeInterval(60), profile: "/other/.claude"))
        await settle()
        XCTAssertNotEqual(store.indicatorState?.usedPercent, 99, "another profile's run never reaches the pill")
        XCTAssertNotNil(store.indicatorState)

        store.setDisplayOverlayAllowed(false)
        let reverted = await waitUntil { store.indicatorState?.usedPercent == 42 }
        XCTAssertTrue(reverted, "revoking overlay consent restores the underlying CLI reading")
        store.deactivate()
        await service.shutdown()
    }

    // MARK: - Grouped detail buckets (Antigravity)

    func testDetailBucketStoreAutoRefreshesAntigravityGroupsAtBoundedDisplayCadence() async {
        let clock = MutableClock(start)
        let formatter = ISO8601DateFormatter()
        let weeklyReset = formatter.string(from: start.addingTimeInterval(300_000))
        let fiveHourReset = formatter.string(from: start.addingTimeInterval(14400))
        let data = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.824,"reset_time":"\(weeklyReset)"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.99,"reset_time":"\(fiveHourReset)"},
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1.0},
            {"id":"3p-5h","window":"5h","remaining_fraction":1.0}
        ]}]}}}
        """.utf8)
        let reader = SnapshotReader {
            try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: data, at: clock.now))
        }
        var policy = ProviderUsageRefreshPolicy.antigravityCLI
        policy.evaluationInterval = 0.02
        let service = ProviderAccountQuotaService(
            policy: policy,
            now: { clock.now },
            read: { _ in try await reader.read() }
        )
        await service.setEnabled(true)
        let store = ProviderQuotaUIStore(
            service: service,
            settingsProvider: { true },
            detailBucketIDs: AntigravityUsageGroup.allCases.map(\.bucketID),
            now: { clock.now },
            freshnessInterval: 0
        )
        let indicator = ProviderQuotaIndicatorStore(store: store)
        store.activate()

        let loaded = await waitUntil {
            indicator.bucketIndicatorStates[AntigravityUsageGroup.gemini.bucketID]?.usedPercent == 18
                && indicator.state?.isUpdating == false
        }
        XCTAssertTrue(loaded, "grouped provider auto-loads on display activation without manual click")
        XCTAssertEqual(indicator.bucketIndicatorStates[AntigravityUsageGroup.gemini.bucketID]?.shortWindowPercent, 1)
        XCTAssertEqual(indicator.bucketIndicatorStates[AntigravityUsageGroup.thirdParty.bucketID]?.usedPercent, 0)
        XCTAssertEqual(indicator.bucketIndicatorStates[AntigravityUsageGroup.thirdParty.bucketID]?.shortWindowPercent, 0)
        let initialReads = await reader.count
        XCTAssertEqual(initialReads, 1)

        // Past Antigravity's 10-minute display age (not 42 hours for a weekly window), it auto-refreshes.
        clock.advance(by: 11 * 60)
        let autoRefreshed = await waitUntil { await reader.count == 2 }
        XCTAssertTrue(autoRefreshed, "Antigravity groups auto-refresh at the 10-minute display cadence")

        await reader.setHold(true)
        clock.advance(by: 20)
        store.refresh()
        XCTAssertEqual(indicator.state?.isUpdating, true, "details entry dims while manual refresh is in flight")
        XCTAssertEqual(indicator.bucketIndicatorStates[AntigravityUsageGroup.gemini.bucketID]?.isUpdating, true)
        await reader.release()
        let manualDone = await waitUntil { await reader.count == 3 && !store.isRefreshing }
        XCTAssertTrue(manualDone)

        store.setEnabled(false)
        XCTAssertNil(indicator.state)
        XCTAssertTrue(indicator.bucketIndicatorStates.isEmpty)
        store.deactivate()
        await service.shutdown()
    }

    private actor SnapshotReader {
        private let makeSnapshot: @Sendable () throws -> ProviderQuotaSnapshot
        private(set) var count = 0
        private var hold = false
        private var held: [CheckedContinuation<Void, Never>] = []

        init(_ makeSnapshot: @escaping @Sendable () throws -> ProviderQuotaSnapshot) {
            self.makeSnapshot = makeSnapshot
        }

        func setHold(_ hold: Bool) {
            self.hold = hold
        }

        func release() {
            hold = false
            let pending = held
            held = []
            pending.forEach { $0.resume() }
        }

        func read() async throws -> ProviderQuotaSnapshot {
            count += 1
            if hold {
                await withCheckedContinuation { held.append($0) }
            }
            return try makeSnapshot()
        }
    }

    // MARK: - Helpers

    /// Record the state before each mutation. A transient nil is visible on the next
    /// change even if the entire refresh happens in a single turn of the main actor.
    @MainActor
    private final class IndicatorChanges {
        private let indicator: ProviderQuotaIndicatorStore
        private(set) var previousStates: [ProviderQuotaIndicatorState?] = []

        init(_ indicator: ProviderQuotaIndicatorStore) {
            self.indicator = indicator
            observe()
        }

        private func observe() {
            withObservationTracking {
                _ = indicator.state
            } onChange: { [weak self] in
                // Observation calls willSet synchronously on the store's main actor.
                // Re-arm here so a task hop cannot coalesce consecutive changes.
                MainActor.assumeIsolated {
                    guard let recorder = self else { return }
                    recorder.previousStates.append(recorder.indicator.state)
                    recorder.observe()
                }
            }
        }
    }

    private func sdkSnapshot(utilization: Double, observedAt: Date, profile: String) throws -> ProviderQuotaSnapshot {
        let delta = try XCTUnwrap(ClaudeProviderQuotaMapper.delta(
            from: .init(status: .allowed, rateLimitType: "five_hour", utilization: utilization),
            observedAt: observedAt
        ))
        guard case let .merged(value) = ProviderQuotaMerge.apply(delta, to: nil) else { throw NSError(domain: "overlay", code: 1) }
        return ProviderQuotaSnapshot(
            accountKey: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: profile),
            buckets: value.buckets, facets: value.facets, source: value.source, coverage: value.coverage, observedAt: value.observedAt
        )
    }

    private func fiveHourSnapshot(used: Double, observedAt: Date, resetsAt: Date?, profile: String = "profile") -> ProviderQuotaSnapshot {
        Self.snapshot(used: used, observedAt: observedAt, resetsAt: resetsAt, profile: profile)
    }

    fileprivate nonisolated static func snapshot(used: Double, observedAt: Date, resetsAt: Date?, profile: String = "profile") -> ProviderQuotaSnapshot {
        let bucketID = ProviderQuotaBucketID.synthesizedDefault
        let window = ProviderQuotaWindow(
            key: .init(bucketID: bucketID, nativeRole: "five_hour"),
            percent: ProviderQuotaPercent(rawValue: used, sense: .used, declaredUpperBound: 100),
            windowDuration: 5 * 3600,
            resetsAt: resetsAt,
            observedAt: observedAt
        )
        let bucket = ProviderQuotaBucket(
            bucketID: bucketID,
            displayLabel: nil,
            nativeModelAlias: nil,
            scope: .accountWide,
            reachedType: nil,
            isReached: nil,
            planType: nil,
            credits: nil,
            spendControl: nil,
            windows: [window]
        )
        return ProviderQuotaSnapshot(
            accountKey: .init(lineage: .anthropicFirstParty, opaqueAccountID: nil, credentialProfileID: profile),
            buckets: [bucket],
            facets: .empty,
            source: .claudeCLIUsage,
            coverage: .accountWideAggregateOnly,
            observedAt: observedAt
        )
    }

    private func makeStore(source: ScriptedSource, clock: MutableClock) -> ProviderQuotaUIStore {
        ProviderQuotaUIStore(service: source, settingsProvider: { true }, now: { clock.now }, freshnessInterval: 0)
    }

    private func makeLiveStore(
        reader: Reader,
        clock: MutableClock,
        policy customPolicy: ProviderUsageRefreshPolicy? = nil,
        fastCadence: Bool = true
    ) async -> (ProviderQuotaUIStore, ProviderAccountQuotaService) {
        var policy = customPolicy ?? .claudeCLI
        if fastCadence {
            policy.evaluationInterval = 0.02
        }
        let service = ProviderAccountQuotaService(
            policy: policy,
            now: { clock.now },
            read: { _ in try await reader.read() }
        )
        await service.setEnabled(true)
        let store = ProviderQuotaUIStore(service: service, settingsProvider: { true }, now: { clock.now }, freshnessInterval: 0)
        return (store, service)
    }

    private func settle() async {
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ start: Date) {
            current = start
        }

        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by interval: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(interval)
            lock.unlock()
        }
    }

    private actor ScriptedSource: ProviderQuotaObserving {
        private var continuation: AsyncStream<ProviderUsageUpdate>.Continuation?
        private var current: ProviderQuotaStatus = .idle
        private(set) var manualReads = 0

        func subscribe(_: ProviderUsageDemand) -> AsyncStream<ProviderUsageUpdate> {
            let (stream, continuation) = AsyncStream<ProviderUsageUpdate>.makeStream()
            self.continuation = continuation
            continuation.yield(ProviderUsageUpdate(status: current, isReading: false))
            return stream
        }

        func emit(_ status: ProviderQuotaStatus) {
            current = status
            continuation?.yield(ProviderUsageUpdate(status: status, isReading: false))
        }

        func setEnabled(_: Bool) {}
        func setAppActive(_: Bool) {}
        func refresh(_ trigger: ProviderUsageRefreshTrigger) {
            if trigger == .manual { manualReads += 1 }
        }

        func latestSnapshot() -> ProviderQuotaSnapshot? {
            current.snapshot
        }
    }

    actor Reader {
        enum Mode { case succeed, fail, hold }
        private(set) var count = 0
        private var mode: Mode = .succeed
        private var percent: Double = 42
        private var held: [CheckedContinuation<Void, Never>] = []
        private let clock: MutableClock
        private let age: TimeInterval

        init(clock: MutableClock, age: TimeInterval) {
            self.clock = clock
            self.age = age
        }

        func setMode(_ mode: Mode) {
            self.mode = mode
        }

        func setPercent(_ percent: Double) {
            self.percent = percent
        }

        func release() {
            let pending = held
            held = []
            pending.forEach { $0.resume() }
        }

        func read() async throws -> ProviderQuotaSnapshot {
            count += 1
            switch mode {
            case .fail:
                throw ProviderQuotaReadError.transport
            case .hold:
                await withCheckedContinuation { held.append($0) }
            case .succeed:
                break
            }
            let observedAt = clock.now.addingTimeInterval(-age)
            return ProviderQuotaIndicatorLifecycleTests.snapshot(used: percent, observedAt: observedAt, resetsAt: observedAt.addingTimeInterval(4.9 * 3600))
        }
    }
}
