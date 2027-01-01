import Foundation
import Observation
import os
@testable import RepoPromptProviderQuota
@testable import RepoPromptSettingsUI
import XCTest

/// View-lifetime behaviour of the MainActor quota store.
///
/// The store is the only quota type on the main actor, so the contract under test is about
/// lifetime and publication discipline: nothing starts while opted out, everything
/// view-scoped stops on disappear, and freshness ages without spending a provider read.
@MainActor
final class ProviderQuotaUIStoreTests: XCTestCase {
    // MARK: - Test doubles

    private actor FakeQuotaClient: CodexQuotaAppServerClient {
        private(set) var requestedMethods: [String] = []
        private var notificationContinuation: AsyncStream<CodexQuotaNotification>.Continuation?
        private let response: [String: CodexJSONValue]
        /// After the first read, answer with no usage (not evidence of change) so a cached
        /// reading keeps aging.
        private var emptyAfterFirstRead = false

        init(response: [String: CodexJSONValue]) {
            self.response = response
        }

        func startIfNeeded() async throws {}

        func subscribeNotifications() async -> AsyncStream<CodexQuotaNotification> {
            let (stream, continuation) = AsyncStream<CodexQuotaNotification>.makeStream()
            notificationContinuation = continuation
            return stream
        }

        func request(method: String, params _: [String: CodexJSONValue]?, timeout _: TimeInterval?) async throws -> [String: CodexJSONValue] {
            requestedMethods.append(method)
            return emptyAfterFirstRead && requestedMethods.count > 1 ? [:] : response
        }

        func answerEmptyAfterFirstRead() {
            emptyAfterFirstRead = true
        }

        func stop() async {}

        func readCount() -> Int {
            requestedMethods.count
        }
    }

    /// Test clock the store reads through its injected `now` closure.
    private final class MutableClock: @unchecked Sendable {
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

    private final class SettingsFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) {
            self.value = value
        }

        var current: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: Bool) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func readResponse(usedPercent: Int, windowDurationMins: Int = 300) -> [String: CodexJSONValue] {
        [
            "accountId": .string("acct-123"),
            "rateLimits": .object([
                "limitId": .string("codex"),
                "limitName": .string("Codex"),
                "primary": .object(["usedPercent": .number(Double(usedPercent)), "windowDurationMins": .number(Double(windowDurationMins))])
            ])
        ]
    }

    private func makeStore(
        enabled: Bool,
        clock: MutableClock,
        flag: SettingsFlag,
        client: FakeQuotaClient,
        freshnessInterval: TimeInterval = 0
    ) async -> (ProviderQuotaUIStore, CodexProviderQuotaService) {
        var policy = ProviderUsageRefreshPolicy.codexAppServer
        if freshnessInterval > 0 {
            policy.evaluationInterval = freshnessInterval
        }
        let service = CodexProviderQuotaService(
            clientFactory: { client },
            accountIDProvider: { "acct-123" },
            requestTimeout: 5,
            policy: policy,
            now: { clock.now }
        )
        if enabled {
            await service.setEnabled(true)
        }
        let store = ProviderQuotaUIStore(
            service: service,
            settingsProvider: { flag.current },
            now: { clock.now },
            freshnessInterval: freshnessInterval
        )
        return (store, service)
    }

    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    // MARK: - Activate / deactivate

    func testSharedProjectionStaysObservedUntilLastSurfaceDisappears() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: true, clock: clock, flag: flag, client: client)
        let first = UUID()
        let second = UUID()
        store.activate(surfaceID: first)
        store.activate(surfaceID: second)
        let observed = await waitUntil { await service.test_subscriberCount() == 1 }
        XCTAssertTrue(observed, "surfaces share one provider subscription")
        store.deactivate(surfaceID: first)
        let stillObserved = await service.test_subscriberCount()
        XCTAssertEqual(stillObserved, 1)
        store.deactivate(surfaceID: second)
        let released = await waitUntil { await service.test_subscriberCount() == 0 }
        XCTAssertTrue(released, "last surface releases provider observation")
        await service.shutdown()
    }

    func testActivateWhileOptedOutStartsNothing() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(false)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: false, clock: clock, flag: flag, client: client)

        store.activate()
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(store.state, .hidden)
        let subscribers = await service.test_subscriberCount()
        XCTAssertEqual(subscribers, 0, "an opted-out surface never subscribes")
        let reads = await client.readCount()
        XCTAssertEqual(reads, 0, "and never spends a read")
        store.deactivate()
        await service.shutdown()
    }

    func testEnablingWhileSurfaceIsInactiveStartsNothing() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: false, clock: clock, flag: flag, client: client)

        // Models an app_settings write while the Settings pane is closed. Persisted intent
        // may change, but surface observation remains the activation boundary.
        await service.setEnabled(true)
        store.setEnabled(true)
        let enabled = await waitUntil { await service.test_status() == .idle }
        XCTAssertTrue(enabled)

        XCTAssertEqual(store.state, .hidden)
        let subscribers = await service.test_subscriberCount()
        let hasTransport = await service.test_hasTransport()
        let reads = await client.readCount()
        XCTAssertEqual(subscribers, 0)
        XCTAssertFalse(hasTransport)
        XCTAssertEqual(reads, 0)
        await service.shutdown()
    }

    func testActivateSubscribesAndDeactivateReleases() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: true, clock: clock, flag: flag, client: client)

        store.activate()
        let subscribed = await waitUntil { await service.test_subscriberCount() == 1 }
        XCTAssertTrue(subscribed, "an enabled surface observes")

        let loaded = await waitUntil {
            if case .loaded = store.state { true } else { false }
        }
        XCTAssertTrue(loaded, "and projects a snapshot")

        store.deactivate()
        let released = await waitUntil { await service.test_subscriberCount() == 0 }
        XCTAssertTrue(released, "disappearing releases the subscription")
        let tornDown = await waitUntil { await service.test_hasTransport() == false }
        XCTAssertTrue(tornDown, "which lets the service reclaim its transport")
        await service.shutdown()
    }

    func testActivateDeactivateActivateReSubscribesExactlyOnce() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: true, clock: clock, flag: flag, client: client)

        store.activate()
        _ = await waitUntil { await service.test_subscriberCount() == 1 }
        store.deactivate()
        _ = await waitUntil { await service.test_subscriberCount() == 0 }
        store.activate()

        let resubscribed = await waitUntil { await service.test_subscriberCount() == 1 }
        XCTAssertTrue(resubscribed, "reappearing observes again")

        // Repeated activate must not stack observers.
        store.activate()
        try? await Task.sleep(nanoseconds: 120_000_000)
        let subscribers = await service.test_subscriberCount()
        XCTAssertEqual(subscribers, 1, "activate is idempotent")
        store.deactivate()
        await service.shutdown()
    }

    func testDisablingViaSettingsTearsDownWhileTheSurfaceStaysVisible() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: true, clock: clock, flag: flag, client: client)

        store.activate()
        _ = await waitUntil { await service.test_subscriberCount() == 1 }

        // The pane is still on screen; only the setting changed.
        flag.set(false)
        store.setEnabled(false)

        XCTAssertEqual(store.state, .hidden)
        let tornDown = await waitUntil { await service.test_hasTransport() == false }
        XCTAssertTrue(tornDown, "disabling stops the process without waiting for the pane to close")
        let released = await waitUntil { await service.test_subscriberCount() == 0 }
        XCTAssertTrue(released)
        store.deactivate()
        await service.shutdown()
    }

    func testHiddenThenClosedSurfaceStaysHiddenAndPausedSurfaceKeepsItsValue() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: true, clock: clock, flag: flag, client: client)

        store.activate()
        let loaded = await waitUntil { store.indicatorState?.usedPercent == 62 }
        XCTAssertTrue(loaded)

        // Pausing keeps the sticky value; a settings reconciliation while paused must not wipe it.
        store.deactivate()
        let released = await waitUntil { await service.test_subscriberCount() == 0 }
        XCTAssertTrue(released)
        store.setEnabled(true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.indicatorState?.usedPercent, 62, "settings tick while paused keeps the sticky value")

        // Hiding while visible clears the indicator and stays hidden when the surface later closes.
        store.activate()
        let resumed = await waitUntil { await service.test_subscriberCount() == 1 }
        XCTAssertTrue(resumed)
        flag.set(false)
        store.setEnabled(false)
        XCTAssertEqual(store.state, .hidden)
        XCTAssertNil(store.indicatorState)
        store.deactivate()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.state, .hidden)
        XCTAssertNil(store.indicatorState)
        await service.shutdown()
    }

    func testResumingAfterSignOutWithholdsThePausedAccountUntilReplay() async {
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(
            enabled: true, clock: MutableClock(start), flag: SettingsFlag(true), client: client
        )
        store.activate()
        let loaded = await waitUntil { store.indicatorState?.usedPercent == 62 }
        XCTAssertTrue(loaded)
        store.deactivate()
        let paused = await waitUntil { await service.test_subscriberCount() == 0 }
        XCTAssertTrue(paused)
        await service.handleSignOutOrAccountChange(authGeneration: 1)
        store.activate()
        XCTAssertNil(store.indicatorState?.usedPercent, "A stale percentage must not be visible for even the first render")
        XCTAssertTrue(store.bucketIndicatorStates.isEmpty)
        let replayed = await waitUntil {
            if case .idle = store.state { return true }
            return false
        }
        XCTAssertTrue(replayed)
        XCTAssertNil(store.indicatorState?.usedPercent)
        store.deactivate()
        await service.shutdown()
    }

    func testPassiveCodexLeaseStartsNoProcess() async {
        let clock = MutableClock(start)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let service = CodexProviderQuotaService(
            clientFactory: { client },
            accountIDProvider: { "acct-123" },
            requestTimeout: 5,
            now: { clock.now }
        )
        await service.setEnabled(true)

        let passive = await service.subscribe(.passive)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let hasTransportPassive = await service.test_hasTransport()
        let readsPassive = await client.readCount()
        XCTAssertFalse(hasTransportPassive, "a passive routing lease must not launch the app-server")
        XCTAssertEqual(readsPassive, 0)

        let display = await service.subscribe(.display)
        let started = await waitUntil { await client.readCount() == 1 }
        XCTAssertTrue(started, "display demand launches the app-server and primes usage")
        withExtendedLifetime((passive, display)) {}
        await service.shutdown()
    }

    // MARK: - Freshness revalidation

    func testFreshnessRevalidationAgesWordingAndSpendsAtMostOneGatedRead() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        await client.answerEmptyAfterFirstRead()
        // Fast interval so the test does not wait a real minute.
        let (store, service) = await makeStore(
            enabled: true,
            clock: clock,
            flag: flag,
            client: client,
            freshnessInterval: 0.05
        )

        store.activate()
        let loaded = await waitUntil {
            if case .loaded = store.state { true } else { false }
        }
        XCTAssertTrue(loaded)
        let readsAfterPriming = await client.readCount()

        guard case let .loaded(_, freshFootnote, _) = store.state else {
            return XCTFail("expected loaded")
        }
        XCTAssertNil(freshFootnote, "a fresh reading carries no age caveat")

        // Age the clock past the 5-hour window's horizon without any provider event.
        clock.advance(by: 3 * 3600)

        let aged = await waitUntil {
            if case let .loaded(_, footnote, _) = store.state { return footnote != nil }
            return false
        }
        XCTAssertTrue(aged, "wording ages on its own")

        guard case let .loaded(_, staleFootnote, _) = store.state else {
            return XCTFail("expected loaded")
        }
        XCTAssertEqual(try? XCTUnwrap(staleFootnote), "Last seen 3 hours ago — may be out of date")

        // Many ticks pass; the aged reading triggers the service's display cadence, which
        // admits once (automatic gap) and never repeats while the clock stands still.
        try? await Task.sleep(nanoseconds: 300_000_000)
        let readsAfterAging = await client.readCount()
        XCTAssertEqual(readsAfterAging, readsAfterPriming + 1, "an aged reading spends exactly one admission-gated read")
        guard case let .loaded(_, stillStale, _) = store.state else { return XCTFail("expected loaded") }
        XCTAssertEqual(stillStale, "Last seen 3 hours ago — may be out of date", "an empty answer is not evidence of refill")
        store.deactivate()
        await service.shutdown()
    }

    func testFreshnessRevalidationIsEqualityGated() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(
            enabled: true,
            clock: clock,
            flag: flag,
            client: client
        )

        store.activate()
        let loaded = await waitUntil {
            if case .loaded = store.state { true } else { false }
        }
        XCTAssertTrue(loaded)

        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.state
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }

        // The clock does not move, so every revalidation projects an identical value.
        store.revalidateFreshness()
        store.revalidateFreshness()
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(
            invalidations.withLock { $0 },
            0,
            "an unchanged projection must not republish and invalidate the view"
        )

        clock.advance(by: 3 * 3600)
        store.revalidateFreshness()
        let invalidated = await waitUntil { invalidations.withLock { $0 } == 1 }
        XCTAssertTrue(invalidated, "a change in freshness must invalidate the settings view")
        store.deactivate()
        await service.shutdown()
    }

    func testFreshnessRevalidationStopsOnDeactivate() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(
            enabled: true,
            clock: clock,
            flag: flag,
            client: client,
            freshnessInterval: 0.05
        )

        store.activate()
        let loaded = await waitUntil {
            if case .loaded = store.state { true } else { false }
        }
        XCTAssertTrue(loaded)

        store.deactivate()
        let stateAtDeactivate = store.state
        clock.advance(by: 3 * 3600)
        try? await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(
            store.state,
            stateAtDeactivate,
            "no view-lifetime work survives disappear"
        )
        await service.shutdown()
    }

    // MARK: - Refresh latch

    func testRefreshIsIgnoredWhileHidden() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(false)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: false, clock: clock, flag: flag, client: client)

        store.activate()
        store.refresh()

        XCTAssertFalse(store.isRefreshing, "a hidden surface never latches")
        try? await Task.sleep(nanoseconds: 150_000_000)
        let reads = await client.readCount()
        XCTAssertEqual(reads, 0)
        store.deactivate()
        await service.shutdown()
    }

    func testDeactivateReleasesTheRefreshLatch() async {
        let clock = MutableClock(start)
        let flag = SettingsFlag(true)
        let client = FakeQuotaClient(response: readResponse(usedPercent: 62))
        let (store, service) = await makeStore(enabled: true, clock: clock, flag: flag, client: client)

        store.activate()
        _ = await waitUntil { await service.test_subscriberCount() == 1 }
        let loaded = await waitUntil {
            if case .loaded = store.state { true } else { false }
        }
        XCTAssertTrue(loaded)

        store.refresh()
        XCTAssertTrue(store.isRefreshing, "a manual refresh latches the spinner")

        store.deactivate()
        XCTAssertFalse(
            store.isRefreshing,
            "a surface that disappears mid-refresh must not come back stuck in a spinner"
        )
        await service.shutdown()
    }
}
