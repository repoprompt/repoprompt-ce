import Foundation
@testable import RepoPromptProviderQuota
import XCTest

final class ProviderAccountQuotaServiceTests: XCTestCase {
    private static let instant = Date(timeIntervalSince1970: 2_000_000_000)
    private let instant = ProviderAccountQuotaServiceTests.instant

    private static func reading(percent: Double = 1, accountID: String = "account", profileID: String = "profile", at date: Date = instant) throws -> ProviderQuotaSnapshot {
        try ClaudeAccountUsageMapper.snapshot(
            data: Data("{\"five_hour\":{\"utilization\":\(percent),\"resets_at\":\"2034-01-01T00:00:00Z\"},\"seven_day\":{\"utilization\":null,\"resets_at\":null}}".utf8),
            account: .init(lineage: .anthropicFirstParty, opaqueAccountID: accountID, credentialProfileID: profileID),
            observedAt: date
        )
    }

    private static func antigravityWeeklyOnlyReading(at date: Date = instant) throws -> ProviderQuotaSnapshot {
        let formatter = ISO8601DateFormatter()
        let weeklyReset = formatter.string(from: date.addingTimeInterval(400_000))
        let data = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8,"reset_time":"\(weeklyReset)"}
        ]}]}}}
        """.utf8)
        return try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: data, at: date))
    }

    private func reading(percent: Double = 1, accountID: String = "account", profileID: String = "profile") throws -> ProviderQuotaSnapshot {
        try Self.reading(percent: percent, accountID: accountID, profileID: profileID)
    }

    /// Claude's production policy with a fast wall-clock re-check, so cadence tests do not
    /// wait a real minute. Every admission number stays the production value.
    private var fastClaudePolicy: ProviderUsageRefreshPolicy {
        var policy = ProviderUsageRefreshPolicy.claudeCLI
        policy.evaluationInterval = 0.02
        return policy
    }

    private var fastAntigravityPolicy: ProviderUsageRefreshPolicy {
        var policy = ProviderUsageRefreshPolicy.antigravityCLI
        policy.evaluationInterval = 0.02
        return policy
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    private func next(_ iterator: inout AsyncStream<ProviderUsageUpdate>.Iterator, where match: (ProviderQuotaStatus) -> Bool) async -> ProviderQuotaStatus? {
        while let update = await iterator.next() {
            if match(update.status) { return update.status }
        }
        return nil
    }

    // MARK: - Demand

    func testPassiveDemandNeverStartsAutomaticReads() async throws {
        let counter = try ReadCounter(value: reading())
        let service = ProviderAccountQuotaService(policy: fastClaudePolicy, now: { [instant] in instant }) { _ in await counter.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.passive)
        await service.refresh(.foreground)
        await service.refresh(.display)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let automatic = await counter.count
        XCTAssertEqual(automatic, 0, "routing observation alone never spawns a CLI read")
        let loopRunning = await service.test_isDisplayLoopRunning()
        XCTAssertFalse(loopRunning)
        await service.refresh(.manual)
        let manual = await counter.count
        XCTAssertEqual(manual, 1)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testDisplayDemandReadsOnceAndCoalescesForegroundSubscribersAndClicks() async throws {
        let value = try reading()
        let date = instant
        let counter = ReadCounter(value: value)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { date }, read: { _ in await counter.read() })
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        var iterator = stream.makeAsyncIterator()
        _ = await next(&iterator) { if case .loaded = $0 { true } else { false } }
        await service.refresh(.foreground)
        let other = await service.subscribe(.display)
        await service.refresh(.foreground)
        await service.refresh(.manual)
        let count = await counter.count
        XCTAssertEqual(count, 1, "a fresh reading is not re-read by foreground, extra surfaces, or an immediate click")
        await service.shutdown()
        withExtendedLifetime((stream, other)) {}
    }

    func testManualGrantKeepsDisplayReadsOffWithoutDisablingApprovedActions() async throws {
        let clock = TestClock(instant)
        let counter = try ReadCounter(value: Self.antigravityWeeklyOnlyReading())
        let service = ProviderAccountQuotaService(policy: .antigravityCLI, now: { clock.now }) { _ in await counter.read() }
        await service.setEnabled(true, displayReads: .manualOnly)
        let stream = await service.subscribe(.display)
        await service.refresh(.display)
        await service.refresh(.activity)
        await service.refresh(.foreground)
        let automatic = await counter.count
        XCTAssertEqual(automatic, 0)
        await service.refresh(.manual)
        let manual = await counter.count
        XCTAssertEqual(manual, 1)
        clock.advance(by: 3600)
        await service.refreshForAdvisory { false }
        let declined = await counter.count
        XCTAssertEqual(declined, 1)
        await service.refreshForAdvisory { true }
        let admitted = await counter.count
        XCTAssertEqual(admitted, 2)
        clock.advance(by: 3600)
        await service.setEnabled(true, displayReads: .automatic)
        let resumed = await waitUntil { await counter.count == 3 }
        XCTAssertTrue(resumed)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testOldClaudeGrantChecksOnceAndStillAcceptsManualRefresh() async throws {
        let clock = TestClock(instant)
        let counter = try ReadCounter(value: reading())
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { clock.now }) { _ in await counter.read() }
        await service.setEnabled(true, displayReads: .once)
        let stream = await service.subscribe(.display)
        let initial = await waitUntil { await service.latestSnapshot() != nil }
        XCTAssertTrue(initial)
        clock.advance(by: 3600)
        await service.refresh(.display)
        await service.refresh(.activity)
        await service.refresh(.foreground)
        let automatic = await counter.count
        XCTAssertEqual(automatic, 1)
        await service.refresh(.manual)
        let clicked = await counter.count
        XCTAssertEqual(clicked, 2)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testInactiveFirstDisplayWaitsForActivationAndRechecksAfterCacheHydration() async throws {
        let clock = TestClock(instant.addingTimeInterval(3600))
        let cache = try ReadGate(value: reading())
        let counter = CountingReader { try Self.reading(at: clock.now) }
        let service = ProviderAccountQuotaService(
            policy: .claudeCLI, appActive: false,
            cachedRead: { try? await cache.read() }, now: { clock.now }, read: { _ in try await counter.read() }
        )
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        let activeLoop = await service.test_isDisplayLoopRunning()
        XCTAssertFalse(activeLoop)
        let blocked = await waitUntil { await cache.started }
        XCTAssertTrue(blocked)
        await service.setAppActive(true)
        let refresh = Task { await service.refresh(.activity) }
        await service.setAppActive(false)
        await cache.release()
        await refresh.value
        await service.refresh(.display)
        await service.refresh(.foreground)
        await service.refresh(.activity)
        let inactive = await counter.count
        XCTAssertEqual(inactive, 0)
        await service.setAppActive(true)
        let resumed = await waitUntil { await service.latestSnapshot()?.observedAt == clock.now }
        XCTAssertTrue(resumed)
        let reads = await counter.count
        XCTAssertEqual(reads, 1)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    // MARK: - Cadence (Claude & Antigravity)

    func testVisibleClaudeReadingIsReReadOnceItIsTenMinutesOld() async {
        let clock = TestClock(instant)
        let counter = CountingReader { try Self.reading(at: clock.now) }
        let service = ProviderAccountQuotaService(policy: fastClaudePolicy, now: { clock.now }) { _ in try await counter.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        let first = await waitUntil { await service.latestSnapshot() != nil }
        XCTAssertTrue(first)

        clock.advance(by: 9 * 60)
        await service.refresh(.display)
        let beforeDue = await counter.count
        XCTAssertEqual(beforeDue, 1, "a 9-minute-old reading is still within the display age")

        clock.advance(by: 2 * 60)
        let reread = await waitUntil { await service.latestSnapshot()?.observedAt == clock.now }
        XCTAssertTrue(reread, "the 5-hour window no longer waits 75 minutes to be considered out of date")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testVisibleAntigravityWeeklyReadingReReadsAtTenMinutesAndAfterTurnActivity() async {
        let clock = TestClock(instant)
        let counter = CountingReader { try Self.antigravityWeeklyOnlyReading(at: clock.now) }
        let service = ProviderAccountQuotaService(policy: fastAntigravityPolicy, now: { clock.now }) { _ in try await counter.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        let first = await waitUntil { await service.latestSnapshot() != nil }
        XCTAssertTrue(first)

        clock.advance(by: 9 * 60)
        await service.refresh(.display)
        let beforeDue = await counter.count
        XCTAssertEqual(beforeDue, 1)

        clock.advance(by: 2 * 60)
        let reread = await waitUntil { await service.latestSnapshot()?.observedAt == clock.now }
        XCTAssertTrue(reread, "weekly Antigravity readings refresh at 10 minutes instead of waiting 42 hours")

        clock.advance(by: 60)
        await service.refresh(.activity)
        let tooSoon = await counter.count
        XCTAssertEqual(tooSoon, 2)

        clock.advance(by: 3 * 60)
        await service.refresh(.activity)
        let afterActivity = await counter.count
        XCTAssertEqual(afterActivity, 3, "a finished Antigravity turn refreshes once the 3-minute cooldown passes")

        await service.setAppActive(false)
        clock.advance(by: 60 * 60)
        await service.refresh(.activity)
        await service.refresh(.foreground)
        await service.refresh(.display)
        let whileInactive = await counter.count
        XCTAssertEqual(whileInactive, 3, "Antigravity idles while the app is out of focus")

        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testDisplayCadencePausesWhileAppInactiveAndForegroundCatchesUp() async {
        let clock = TestClock(instant)
        let counter = CountingReader { try Self.reading(at: clock.now) }
        let service = ProviderAccountQuotaService(policy: fastClaudePolicy, now: { clock.now }) { _ in try await counter.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        let ready = await waitUntil { await service.latestSnapshot() != nil }
        XCTAssertTrue(ready)

        await service.setAppActive(false)
        clock.advance(by: 60 * 60)
        await service.refresh(.activity)
        await service.refresh(.foreground)
        await service.refresh(.display)
        let whileInactive = await counter.count
        XCTAssertEqual(whileInactive, 1, "no CLI launches while the app is in the background")

        await service.setAppActive(true)
        let caughtUp = await waitUntil { await counter.count == 2 }
        XCTAssertTrue(caughtUp, "becoming active re-reads an old reading")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testFinishedRunActivityReadUsesItsShorterGap() async {
        let clock = TestClock(instant)
        let counter = CountingReader { try Self.reading(at: clock.now) }
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { clock.now }) { _ in try await counter.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        let ready = await waitUntil { await service.latestSnapshot() != nil }
        XCTAssertTrue(ready)

        clock.advance(by: 60)
        await service.refresh(.activity)
        let tooSoon = await counter.count
        XCTAssertEqual(tooSoon, 1)

        clock.advance(by: 3 * 60)
        await service.refresh(.activity)
        let afterGap = await counter.count
        XCTAssertEqual(afterGap, 2, "a run that finished 4 minutes after the last read refreshes usage")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    // MARK: - Lifetime and admission

    func testReadStartedForAVanishingSurfaceFinishesAndIsCached() async throws {
        let value = try reading()
        let gate = ReadGate(value: value)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { [instant] in instant }) { _ in try await gate.read() }
        await service.setEnabled(true)
        var stream: AsyncStream<ProviderUsageUpdate>? = await service.subscribe(.display)
        let started = await waitUntil { await gate.started }
        XCTAssertTrue(started)

        stream = nil
        let departed = await waitUntil { await service.test_subscriberCount() == 0 }
        XCTAssertTrue(departed, "the surface really left before the read finished")
        await gate.release()

        let cached = await waitUntil { await service.latestSnapshot() == value }
        XCTAssertTrue(cached, "a started CLI read is not thrown away by view churn")
        let admission = await service.test_admission()
        XCTAssertEqual(admission.failureCount, 0)
        withExtendedLifetime(stream) {}
        await service.shutdown()
    }

    func testCancelledReadReturnsItsAdmission() async throws {
        let value = try reading()
        let gate = ReadGate(value: value)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { [instant] in instant }) { _ in try await gate.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.passive)
        let requestID = UUID()
        let advisory = Task { await service.refreshForAdvisory(requestID: requestID) { true } }
        let started = await waitUntil { await gate.started }
        XCTAssertTrue(started, "the advisory read was admitted and began")
        let admitted = await service.test_admission()
        XCTAssertNotNil(admitted.lastAttempt)
        await service.cancelAdvisoryRefresh(requestID: requestID)
        await gate.release()
        await advisory.value
        let admission = await service.test_admission()
        XCTAssertNil(admission.lastAttempt, "a cancelled read must not burn a whole automatic gap")
        let update = await service.statusStream(.passive)
        var iterator = update.makeAsyncIterator()
        let settled = await iterator.next()
        XCTAssertEqual(settled, .idle, "a cancelled reading-less read never leaves the surface loading")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testManualRefreshSkipsFailureBackoffButNotProviderRateLimit() async {
        let clock = TestClock(instant)
        let failures = FailureCounter(error: .transport)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { clock.now }) { _ in try await failures.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        let failed = await waitUntil { await service.test_admission().failureCount == 1 }
        XCTAssertTrue(failed)

        clock.advance(by: 15)
        await service.refresh(.foreground)
        let automatic = await failures.count
        XCTAssertEqual(automatic, 1, "automatic triggers respect failure backoff")
        await service.refresh(.manual)
        let manual = await failures.count
        XCTAssertEqual(manual, 2, "the user's Refresh is never silently swallowed by backoff")
        await service.shutdown()
        withExtendedLifetime(stream) {}

        let limited = FailureCounter(error: .rateLimited(until: instant.addingTimeInterval(900)))
        let limitedService = ProviderAccountQuotaService(policy: .claudeCLI, now: { clock.now }) { _ in try await limited.read() }
        await limitedService.setEnabled(true)
        let limitedStream = await limitedService.subscribe(.display)
        let rateLimited = await waitUntil { await limitedService.test_admission().rateLimitedUntil != nil }
        XCTAssertTrue(rateLimited)
        clock.advance(by: 60)
        await limitedService.refresh(.manual)
        await limitedService.refresh(.foreground)
        let limitedCount = await limited.count
        XCTAssertEqual(limitedCount, 1, "an explicit provider rate limit wins over every trigger")
        await limitedService.shutdown()
        withExtendedLifetime(limitedStream) {}
    }

    func testDisplayRefreshDueCapsEveryProviderAtItsBoundedDisplayMaximumAge() throws {
        let value = try reading()
        let weeklyOnly = try Self.antigravityWeeklyOnlyReading()
        XCTAssertEqual(ProviderUsageDisplayCadence.refreshDue(for: value, policy: .claudeCLI, now: instant), instant.addingTimeInterval(10 * 60))
        XCTAssertEqual(ProviderUsageDisplayCadence.refreshDue(for: weeklyOnly, policy: .antigravityCLI, now: instant), instant.addingTimeInterval(10 * 60), "weekly Antigravity readings never fall back to 42 hours")
        XCTAssertEqual(ProviderUsageDisplayCadence.refreshDue(for: value, policy: .codexAppServer, now: instant), instant.addingTimeInterval(5 * 60), "Codex never falls back to 75 minutes")
        XCTAssertEqual(ProviderUsageDisplayCadence.refreshDue(for: nil, policy: .claudeCLI, now: instant), instant)
    }

    func testAdmissionGapsBackoffAndRateLimitPerTrigger() {
        let policy = ProviderUsageRefreshPolicy.claudeCLI
        var admission = ProviderUsageAdmission()
        XCTAssertTrue(admission.permits(.display, now: instant, policy: policy))
        let previous = admission.begin(at: instant)
        XCTAssertNil(previous)
        XCTAssertFalse(admission.permits(.manual, now: instant.addingTimeInterval(5), policy: policy))
        XCTAssertTrue(admission.permits(.manual, now: instant.addingTimeInterval(10), policy: policy))
        XCTAssertTrue(admission.permits(.activity, now: instant.addingTimeInterval(180), policy: policy))
        XCTAssertFalse(admission.permits(.display, now: instant.addingTimeInterval(180), policy: policy))

        // After a transient failure, backoffUntil (60s) governs retry rather than locking out
        // recovery for the full 5-minute automaticMinimumGap.
        admission.fail(.transport, now: instant, policy: policy)
        XCTAssertFalse(admission.permits(.display, now: instant.addingTimeInterval(30), policy: policy), "failure backoff blocks automatic reads before 60s")
        XCTAssertTrue(admission.permits(.manual, now: instant.addingTimeInterval(30), policy: policy), "manual ignores generic backoff")
        XCTAssertTrue(admission.permits(.display, now: instant.addingTimeInterval(60), policy: policy), "automatic retry resumes once 60s backoff elapses")

        admission.fail(.rateLimited(until: instant.addingTimeInterval(900)), now: instant.addingTimeInterval(60), policy: policy)
        XCTAssertFalse(admission.permits(.manual, now: instant.addingTimeInterval(899), policy: policy))
        admission.succeed()
        XCTAssertTrue(admission.permits(.manual, now: instant.addingTimeInterval(899), policy: policy))
    }

    // MARK: - Cache, failure, and hub semantics

    func testAntigravityMissingLimitsAndConsentFailureClearUnverifiedReadings() async throws {
        let snapshot = try Self.antigravityWeeklyOnlyReading()
        let later = instant.addingTimeInterval(20 * 60)
        let service = ProviderAccountQuotaService(policy: .antigravityCLI, cachedRead: { snapshot }, now: { later }) { _ in
            throw ProviderQuotaReadError.antigravityUsageNotReported
        }
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        var iterator = stream.makeAsyncIterator()
        let failed = await next(&iterator) { if case .failed = $0 { true } else { false } }
        if case let .failed(reason, previous) = failed {
            XCTAssertEqual(reason, ProviderQuotaReadError.antigravityUsageNotReported.message)
            XCTAssertNil(previous, "Missing anonymous limits cannot identify the current CLI account")
        } else { XCTFail("expected failure") }
        let retained = await service.latestSnapshot()
        XCTAssertNil(retained, "Do not let old limits exclude the replacement account from routing")
        await service.shutdown()
        withExtendedLifetime(stream) {}

        let consentService = ProviderAccountQuotaService(policy: .antigravityCLI, cachedRead: { snapshot }, now: { later }) { _ in
            throw ProviderQuotaReadError.needsConsent
        }
        await consentService.setEnabled(true)
        let consentStream = await consentService.subscribe(.display)
        var consentIterator = consentStream.makeAsyncIterator()
        let consentFailed = await next(&consentIterator) { if case .failed = $0 { true } else { false } }
        if case let .failed(_, previous) = consentFailed {
            XCTAssertNil(previous, "consent revocation clears cached snapshot")
        } else { XCTFail("expected failure") }
        let cleared = await consentService.latestSnapshot()
        XCTAssertNil(cleared)
        await consentService.shutdown()
        withExtendedLifetime(consentStream) {}
    }

    func testHydratedCacheSurvivesStartupFailureWithoutRestamping() async throws {
        let value = try reading()
        let date = instant.addingTimeInterval(1000)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, cachedRead: { value }, now: { date }, read: { _ in throw ProviderQuotaReadError.cliUnavailable })
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        var iterator = stream.makeAsyncIterator()
        while let update = await iterator.next() {
            if case let .failed(_, previous) = update.status {
                XCTAssertEqual(previous, value)
                XCTAssertEqual(previous?.observedAt, instant)
                break
            }
            if case .loading = update.status { XCTFail("Cache must be visible before live read") }
        }
        let cached = await service.latestSnapshot()
        XCTAssertEqual(cached, value)
        let observing: any ProviderQuotaObserving = service
        let sharedCached = await observing.latestSnapshot()
        XCTAssertEqual(sharedCached, value, "Shared consumers must receive the actor cache")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testAPIUnitsAndUnknownAreNotSDKFractionOrZero() throws {
        let snapshot = try reading()
        XCTAssertEqual(snapshot.buckets[0].windows[0].percent?.rawValue, 1)
        XCTAssertNil(snapshot.buckets[0].window(role: "seven_day")?.percent)
        XCTAssertEqual(snapshot.buckets[0].windows.count, 2, "one plan bucket owns both real account windows")
        let sdk = ClaudeProviderQuotaMapper.delta(from: .init(status: .allowed, resetsAt: nil, rateLimitType: "five_hour", utilization: 1), observedAt: instant)
        guard let sdk, case let .merged(telemetry) = ProviderQuotaMerge.apply(sdk, to: nil) else { return XCTFail("Missing SDK telemetry") }
        XCTAssertEqual(telemetry.buckets[0].windows[0].percent?.rawValue, 100)
        XCTAssertTrue(ProviderUsageSignal.readings(from: telemetry, now: instant).isEmpty)
    }

    func testNewClaudeLimitInventoryKeepsNativeModelIDsDistinctFromLabels() throws {
        let data = Data(#"{"limits":[{"kind":"weekly_scoped","group":"weekly","percent":1,"scope":{"model":{"id":"native-model-id","display_name":"Friendly label"}}},{"kind":"weekly_scoped","percent":null,"scope":{"model":{"display_name":"Unknown identity"}}}]}"#.utf8)
        let snapshot = try ClaudeAccountUsageMapper.snapshot(data: data, account: .init(lineage: .anthropicFirstParty, opaqueAccountID: "account"), observedAt: instant)
        XCTAssertEqual(snapshot.buckets.count, 2)
        XCTAssertEqual(snapshot.buckets[0].scope, .nativeModelAlias("native-model-id"))
        XCTAssertEqual(snapshot.buckets[0].displayLabel, "Friendly label")
        XCTAssertEqual(snapshot.buckets[0].windows[0].percent?.rawValue, 1)
        XCTAssertEqual(snapshot.buckets[1].scope, .unattributed)
        XCTAssertNil(snapshot.buckets[1].windows[0].windowDuration)
        XCTAssertNil(snapshot.buckets[1].windows[0].percent)
    }

    func testFutureProviderRegistersThroughTheSameCachedConsumerPrimitive() async throws {
        let date = instant
        let provider = ProviderUsageProviderID(rawValue: "future-provider")
        let account = ProviderAccountKey(lineage: .provider(id: provider), opaqueAccountID: "fixture-account")
        let windows = try reading().buckets
        let value = ProviderQuotaSnapshot(accountKey: account, buckets: windows, facets: .empty, source: .providerRead(provider), coverage: .accountWide, observedAt: date)
        let fake = ReadCounter(value: value)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { date }, read: { _ in await fake.read() })
        let hub = ProviderUsageHub(sources: [provider: service])
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        var iterator = stream.makeAsyncIterator()
        _ = await next(&iterator) { if case .loaded = $0 { true } else { false } }
        let signals = await hub.signals(for: account, now: date)
        XCTAssertEqual(signals.first?.headroom, .remainingPercent(99))
        XCTAssertFalse(String(reflecting: signals).contains("fixture-account"))
        let count = await fake.count
        XCTAssertEqual(count, 1, "lookup does not acquire another reading")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testProfileKeysNeverClaimSameAccountAcrossProfiles() throws {
        let a = try reading(profileID: "a").accountKey
        let b = try reading(profileID: "b").accountKey
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(a.refersToSameAccount(as: b))
        XCTAssertFalse(String(reflecting: a).contains("opaqueAccountID"))
    }

    func testCachedLookupAndUnauthorizedRouterDemandPerformZeroReads() async throws {
        let date = instant
        let fake = try ReadCounter(value: reading())
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { date }, read: { _ in await fake.read() })
        let hub = ProviderUsageHub(sources: [.claude: service])
        await service.setEnabled(true)
        let cached = await hub.latest(.claude)
        let demand = await hub.updates(.claude, consumer: .routerAdvisory)
        let count = await fake.count
        XCTAssertNil(cached)
        XCTAssertNil(demand)
        XCTAssertEqual(count, 0)
    }

    func testChangedAccountFailureClearsCacheAndPreservesServerRetryAfter() async throws {
        let clock = TestClock(instant)
        let snapshot = try reading()
        let fake = AccountSwitchCounter(value: snapshot, retryAt: instant.addingTimeInterval(900))
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { clock.now }, read: { context in try await fake.read(context) })
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        var iterator = stream.makeAsyncIterator()
        _ = await next(&iterator) { if case .loaded = $0 { true } else { false } }
        clock.advance(by: 15)
        await service.refresh(.manual)
        let cached = await service.latestSnapshot()
        XCTAssertNil(cached, "confirmed account switch cannot retain the prior account's usage")
        clock.advance(by: 15)
        await service.refresh(.manual)
        let expected = await fake.expectedAccounts
        XCTAssertEqual(expected.count, 2, "Retry-After prevents a third request")
        XCTAssertNil(expected[0])
        XCTAssertEqual(expected[1], snapshot.accountKey)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testSignalsRequireExactIdentifiedAccountAndDoNotLoseScopeOrFreshness() async throws {
        let date = instant
        let snapshot = try reading()
        let fake = ReadCounter(value: snapshot)
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { date }, read: { _ in await fake.read() })
        let hub = ProviderUsageHub(sources: [.claude: service])
        await service.setEnabled(true)
        let stream = await service.subscribe(.display)
        var iterator = stream.makeAsyncIterator()
        _ = await next(&iterator) { if case .loaded = $0 { true } else { false } }
        let signals = await hub.signals(for: snapshot.accountKey, now: date)
        XCTAssertEqual(signals.count, 2)
        XCTAssertEqual(signals[0].headroom, .remainingPercent(99))
        XCTAssertEqual(signals[1].headroom, .unknown)
        let wrong = await hub.signals(for: .init(lineage: .anthropicFirstParty, opaqueAccountID: "different", credentialProfileID: "profile"), now: date)
        XCTAssertTrue(wrong.isEmpty)
        let old = await hub.signals(for: snapshot.accountKey, now: date.addingTimeInterval(901))
        XCTAssertFalse(old[0].availability.isFresh)
        let count = await fake.count
        XCTAssertEqual(count, 1)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testFinishedRunNeverReadsForAPassiveRoutingLease() async throws {
        let counter = try ReadCounter(value: reading())
        let service = ProviderAccountQuotaService(policy: .claudeCLI, now: { [instant] in instant }) { _ in await counter.read() }
        await service.setEnabled(true)
        let stream = await service.subscribe(.passive)
        await service.refresh(.activity)
        let count = await counter.count
        XCTAssertEqual(count, 0, "routing reads need the budgeted advisory path")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testIdentityFailureIsNotUndoneByTheOldDiskCache() async throws {
        let cached = try reading()
        let later = instant.addingTimeInterval(3600)
        let service = ProviderAccountQuotaService(policy: fastClaudePolicy, cachedRead: { cached }, now: { later }) { _ in
            throw ProviderQuotaReadError.signInRequired
        }
        await service.setEnabled(true)
        let stream = await service.statusStream()
        var iterator = stream.makeAsyncIterator()
        while let status = await iterator.next() {
            if case .failed = status { break }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await service.refresh(.foreground)
        let snapshot = await service.latestSnapshot()
        XCTAssertNil(snapshot, "the previous sign-in's usage must stay cleared")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    // MARK: - Doubles

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ start: Date) {
            current = start
        }

        var now: Date {
            lock.withLock { current }
        }

        func advance(by interval: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(interval) }
        }
    }

    private actor AccountSwitchCounter {
        let value: ProviderQuotaSnapshot
        let retryAt: Date
        var expectedAccounts: [ProviderAccountKey?] = []
        init(value: ProviderQuotaSnapshot, retryAt: Date) {
            self.value = value
            self.retryAt = retryAt
        }

        func read(_ context: ProviderQuotaReadContext) throws -> ProviderQuotaSnapshot {
            expectedAccounts.append(context.expectedAccount)
            if expectedAccounts.count == 1 { return value }
            throw ProviderQuotaReadError.accountInvalidated(retryAt: retryAt)
        }
    }

    private actor ReadCounter {
        var count = 0
        let value: ProviderQuotaSnapshot
        init(value: ProviderQuotaSnapshot) {
            self.value = value
        }

        func read() -> ProviderQuotaSnapshot {
            count += 1
            return value
        }
    }

    private actor CountingReader {
        var count = 0
        let make: @Sendable () throws -> ProviderQuotaSnapshot
        init(_ make: @escaping @Sendable () throws -> ProviderQuotaSnapshot) {
            self.make = make
        }

        func read() throws -> ProviderQuotaSnapshot {
            count += 1
            return try make()
        }
    }

    private actor FailureCounter {
        var count = 0
        let error: ProviderQuotaReadError
        init(error: ProviderQuotaReadError) {
            self.error = error
        }

        func read() throws -> ProviderQuotaSnapshot {
            count += 1
            throw error
        }
    }

    /// A read that blocks until released, like a slow CLI launch.
    private actor ReadGate {
        let value: ProviderQuotaSnapshot
        private(set) var started = false
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        init(value: ProviderQuotaSnapshot) {
            self.value = value
        }

        func read() async throws -> ProviderQuotaSnapshot {
            started = true
            if !released {
                await withCheckedContinuation { waiter = $0 }
            }
            return value
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }
}
