import Foundation
@testable import RepoPromptProviderQuota
import XCTest

final class ProviderUsageBalancingPrimitivesTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 2_000_000_000)

    private func reading(_ used: Double, duration: TimeInterval = 18000, age: TimeInterval = 0, resetIn: TimeInterval = 18000, reached: Bool? = nil) -> ProviderQuotaSnapshot {
        let bucketID = ProviderQuotaBucketID.synthesizedDefault
        let window = ProviderQuotaWindow(key: .init(bucketID: bucketID, nativeRole: "primary"), percent: .init(rawValue: used, sense: .used, declaredUpperBound: 100), windowDuration: duration, resetsAt: instant.addingTimeInterval(resetIn), observedAt: instant.addingTimeInterval(-age), isReached: reached)
        return .init(accountKey: .codex(accountID: "test"), buckets: [.init(bucketID: bucketID, displayLabel: nil, nativeModelAlias: nil, scope: .accountWide, reachedType: nil, isReached: nil, planType: nil, credits: nil, spendControl: nil, windows: [window])], facets: .empty, source: .codexAppServerRead, coverage: .accountWide, observedAt: window.observedAt)
    }

    func testFreshnessResetLimitsAndUnknownFallback() {
        func project(_ value: ProviderQuotaSnapshot) -> ProviderUsageBalancePolicy.Reading {
            ProviderUsageBalancePolicy.reading(value, now: instant)
        }
        XCTAssertFalse(project(reading(89)).nearLimit)
        XCTAssertTrue(project(reading(90)).nearLimit)
        for used in [5.0, 95.0] {
            XCTAssertTrue(project(reading(used, age: 1800)).known, "30-minute old 5h readings stay valid across Claude/Antigravity refresh gaps")
            XCTAssertFalse(project(reading(used, age: 2701)).known)
            XCTAssertFalse(project(reading(used, resetIn: -1)).known)
        }
        XCTAssertTrue(project(reading(5, reached: true)).blocked)
        XCTAssertTrue(project(reading(95, resetIn: 100)).nearLimit)
        XCTAssertFalse(project(reading(101)).known)
        XCTAssertFalse(project(reading(80, age: -1)).known)
        for strategy in ProviderUsageBalancePolicy.Strategy.allCases {
            XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: project(reading(100)), peer: .init(), strategy: strategy))
            XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: project(reading(95)), peer: .init(), strategy: strategy))
            XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: project(reading(100)), peer: project(reading(90)), strategy: strategy))
        }
    }

    func testWeeklyPaceExpiryAndFreshnessWithoutCapacityInput() {
        let week: TimeInterval = 604_800
        let ahead = ProviderUsageBalancePolicy.reading(reading(55, duration: week, resetIn: week * 0.75), now: instant)
        let behind = ProviderUsageBalancePolicy.reading(reading(55, duration: week, resetIn: week * 0.25), now: instant)
        XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: ahead, peer: behind, strategy: .evenPace))
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: ahead, peer: behind, strategy: .nearLimits))
        XCTAssertTrue(ProviderUsageBalancePolicy.reading(reading(1, duration: week, age: 1800), now: instant).known)
        XCTAssertTrue(ProviderUsageBalancePolicy.reading(reading(1, duration: week, age: 6 * 3600), now: instant).known)
        XCTAssertFalse(ProviderUsageBalancePolicy.reading(reading(1, duration: week, age: 6 * 3600 + 1), now: instant).known)
        let expiring = ProviderUsageBalancePolicy.reading(reading(70, duration: week, resetIn: 36000), now: instant)
        XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: behind, peer: expiring, strategy: .expiringQuota))
        XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: behind, peer: expiring, strategy: .evenPace), "30% left with ten hours to reset is spare allowance about to expire")
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: expiring, peer: behind, strategy: .evenPace))
    }

    /// Regression: Claude 32% used resetting in ~37h vs Codex 6% used resetting in ~6 days. The old
    /// used/elapsed metric scored both ~0.4 and never moved work off Codex, so Claude allowance expired.
    func testEvenPaceMovesWorkToPlanWhoseSpareAllowanceExpiresSooner() {
        let week: TimeInterval = 604_800
        let claude = ProviderUsageBalancePolicy.reading(reading(32, duration: week, resetIn: 37.3 * 3600), now: instant)
        let codex = ProviderUsageBalancePolicy.reading(reading(6, duration: week, resetIn: 143 * 3600), now: instant)
        XCTAssertEqual(claude.weeklySparePace ?? 0, 0.68 / (37.3 / 168), accuracy: 0.001)
        for strategy in [ProviderUsageBalancePolicy.Strategy.evenPace, .expiringQuota] {
            XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: codex, peer: claude, strategy: strategy), "\(strategy)")
            XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: claude, peer: codex, strategy: strategy), "\(strategy)")
        }
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: codex, peer: claude, strategy: .nearLimits))
    }

    func testEvenPaceDoesNotTreatAFreshlyResetPlanAsBehind() {
        let week: TimeInterval = 604_800
        let midWeekUnderused = ProviderUsageBalancePolicy.reading(reading(20, duration: week, resetIn: week / 2), now: instant)
        let justReset = ProviderUsageBalancePolicy.reading(reading(0, duration: week, resetIn: week - 600), now: instant)
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: midWeekUnderused, peer: justReset, strategy: .evenPace))
        XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: justReset, peer: midWeekUnderused, strategy: .evenPace))
        let onPace = ProviderUsageBalancePolicy.reading(reading(50, duration: week, resetIn: week / 2), now: instant)
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: justReset, peer: onPace, strategy: .evenPace), "two plans spending evenly stay put")
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: onPace, peer: justReset, strategy: .evenPace))
    }

    func testEvenPaceNaturallyAdaptsToDifferentPlanCapacities() {
        let capacities = [100.0, 400.0] // Simulation truth, never provided to policy.
        var counts = [0, 0]
        for _ in 0 ..< 200 {
            let values = (0 ..< 2).map { index in
                ProviderUsageBalancePolicy.reading(reading(Double(counts[index]) / capacities[index] * 100, duration: 604_800, resetIn: 302_400), now: instant)
            }
            let usePeer = ProviderUsageBalancePolicy.preferPeer(base: values[0], peer: values[1], strategy: .evenPace)
            counts[usePeer ? 1 : 0] += 1
        }
        XCTAssertTrue((30 ... 50).contains(counts[0]), "Capacity-weighted depletion should send roughly one fifth to the smaller plan: \(counts)")
        XCTAssertEqual(counts.reduce(0, +), 200)
    }

    func testMatchingModelLimitAndExhaustionRemainReachedNearReset() {
        let base = reading(10)
        let id = ProviderQuotaBucketID(rawValue: "scoped")
        let window = ProviderQuotaWindow(key: .init(bucketID: id, nativeRole: "weekly"), percent: .init(rawValue: 100, sense: .used, declaredUpperBound: 100), windowDuration: 604_800, resetsAt: instant.addingTimeInterval(60), observedAt: instant)
        let bucket = ProviderQuotaBucket(bucketID: id, displayLabel: nil, nativeModelAlias: "native-model", scope: .nativeModelAlias("native-model"), reachedType: nil, isReached: nil, planType: nil, credits: nil, spendControl: nil, windows: [window])
        let combined = ProviderQuotaSnapshot(accountKey: base.accountKey, buckets: base.buckets + [bucket], facets: .empty, source: base.source, coverage: .accountWide, observedAt: instant)
        XCTAssertTrue(ProviderUsageBalancePolicy.reading(combined, now: instant, modelAliases: ["native-model"]).blocked)
        XCTAssertFalse(ProviderUsageBalancePolicy.reading(combined, now: instant, modelAliases: ["other-model"]).nearLimit)
        XCTAssertTrue(ProviderUsageBalancePolicy.reading(reading(100, duration: 604_800, resetIn: 60), now: instant).blocked)
    }

    func testExpiringQuotaPreferenceIsTransitiveAndHandlesFiveHourPressureAndMissingReset() throws {
        let week: TimeInterval = 604_800
        // Regression: previously A (75% used, 10h) and B (10% used, 20h) mutually preferred each other.
        let a = ProviderUsageBalancePolicy.reading(reading(75, duration: week, resetIn: 10 * 3600), now: instant)
        let b = ProviderUsageBalancePolicy.reading(reading(10, duration: week, resetIn: 20 * 3600), now: instant)
        let aToB = ProviderUsageBalancePolicy.preferPeer(base: a, peer: b, strategy: .expiringQuota)
        let bToA = ProviderUsageBalancePolicy.preferPeer(base: b, peer: a, strategy: .expiringQuota)
        XCTAssertFalse(aToB && bToA, "Preference must be transitive — never mutually prefer both directions")
        XCTAssertTrue(aToB, "10% used resetting in 20h has far more expiring spare headroom than 75% used in 10h")

        // Five-hour pressure (85% vs 5%) shifts smoothly under evenPace before hitting the 90% wall.
        let hotFiveHour = ProviderUsageBalancePolicy.reading(reading(85, duration: 18000, resetIn: 9000), now: instant)
        let coolFiveHour = ProviderUsageBalancePolicy.reading(reading(5, duration: 18000, resetIn: 9000), now: instant)
        XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: hotFiveHour, peer: coolFiveHour, strategy: .evenPace))
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: coolFiveHour, peer: hotFiveHour, strategy: .evenPace))
        XCTAssertFalse(ProviderUsageBalancePolicy.preferPeer(base: hotFiveHour, peer: coolFiveHour, strategy: .nearLimits))

        // Untouched Antigravity bucket with Unix-epoch reset sentinel (resetsAt == nil) still scores as healthy headroom.
        let untouchedAgyData = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"buckets":[
                {"id":"gemini-weekly","window":"weekly","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"},
                {"id":"gemini-5h","window":"5h","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"}
            ]}
        ]}}}
        """.utf8)
        let agySnapshot = try XCTUnwrap(AntigravityCLIUsageRecord.snapshot(from: untouchedAgyData, at: instant))
        let agyReading = ProviderUsageBalancePolicy.reading(agySnapshot, now: instant, quotaGroup: "gemini")
        let heavilyUsed = ProviderUsageBalancePolicy.reading(reading(80, duration: week, resetIn: week * 0.5), now: instant)
        XCTAssertTrue(agyReading.known)
        XCTAssertEqual(agyReading.weeklySparePace, 1.0)
        XCTAssertTrue(ProviderUsageBalancePolicy.preferPeer(base: heavilyUsed, peer: agyReading, strategy: .evenPace))

        // Bucket-level exhaustion without windows and ordinaryUsageAllowed == false both block.
        let reachedBucketOnly = ProviderQuotaSnapshot(
            accountKey: .codex(accountID: "test"),
            buckets: [.init(bucketID: .synthesizedDefault, displayLabel: nil, nativeModelAlias: nil, scope: .accountWide, reachedType: "rate_limit_reached", isReached: true, planType: nil, credits: nil, spendControl: nil, windows: [])],
            facets: .empty,
            source: .codexAppServerRead,
            coverage: .accountWide,
            observedAt: instant
        )
        XCTAssertTrue(ProviderUsageBalancePolicy.reading(reachedBucketOnly, now: instant).blocked)

        let disallowed = ProviderQuotaSnapshot(
            accountKey: .codex(accountID: "test"),
            buckets: [],
            facets: .init(ordinaryUsageAllowed: false),
            source: .codexAppServerRead,
            coverage: .accountWide,
            observedAt: instant
        )
        XCTAssertTrue(ProviderUsageBalancePolicy.reading(disallowed, now: instant).blocked)
    }

    func testBudgetSurvivesRestartGapDailyCapAndCorruption() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("budget.json")
        let clock = TestClock(instant)
        let budget = ProviderUsageRefreshBudget(url: url, now: { clock.now() })
        let first = await budget.reserve(profile: "fixture", minimumGap: 1800, dailyLimit: 12)
        XCTAssertTrue(first)
        let reopened = ProviderUsageRefreshBudget(url: url, now: { clock.now() })
        let duplicate = await reopened.reserve(profile: "fixture", minimumGap: 1800, dailyLimit: 12)
        XCTAssertFalse(duplicate)
        for _ in 1 ..< 12 {
            clock.advance(1800)
            let admitted = await reopened.reserve(profile: "fixture", minimumGap: 1800, dailyLimit: 12)
            XCTAssertTrue(admitted)
        }
        clock.advance(1800)
        let capped = await reopened.reserve(profile: "fixture", minimumGap: 1800, dailyLimit: 12)
        XCTAssertFalse(capped)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        try Data("bad json".utf8).write(to: url)
        let corrupt = ProviderUsageRefreshBudget(url: url, now: { clock.now() })
        let refused = await corrupt.reserve(profile: "fixture", minimumGap: 1800, dailyLimit: 12)
        XCTAssertFalse(refused)
    }

    func testAdvisoryReadBypassesOnlyStartupLatchNotBackoffOrSingleFlight() async {
        let value = reading(10)
        let clock = TestClock(instant)
        let reads = Counter()
        let service = ProviderAccountQuotaService(periodicReads: false, now: { clock.now() }, read: { _ in
            await reads.increment()
            return value
        })
        await service.setEnabled(true)
        let stream = await service.subscribe()
        var iterator = stream.makeAsyncIterator()
        while let status = await iterator.next() {
            if case .loaded = status { break }
        }
        clock.advance(1800)
        await service.refreshOnForeground()
        let initial = await reads.count
        XCTAssertEqual(initial, 1)
        await service.refreshForAdvisory { false }
        let denied = await reads.count
        XCTAssertEqual(denied, 1)
        await service.refreshForAdvisory { true }
        let admitted = await reads.count
        XCTAssertEqual(admitted, 2)
        await service.refreshForAdvisory { true }
        let floored = await reads.count
        XCTAssertEqual(floored, 2)
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    func testCancellingPendingAdvisoryNeverCancelsInterleavedManualRead() async {
        let value = reading(10)
        let manualValue = reading(20)
        let clock = TestClock(instant)
        let admission = Gate()
        let manualRead = Gate()
        let reads = Counter()
        let service = ProviderAccountQuotaService(periodicReads: false, now: { clock.now() }, read: { context in
            await reads.increment()
            if context.userInitiated { _ = await manualRead.wait()
                return manualValue
            }
            return value
        })
        await service.setEnabled(true)
        let stream = await service.subscribe()
        var iterator = stream.makeAsyncIterator()
        while let status = await iterator.next() {
            if case .loaded = status { break }
        }
        clock.advance(1800)
        let requestID = UUID()
        let advisory = Task { await service.refreshForAdvisory(requestID: requestID) { await admission.wait() } }
        await admission.started()
        let manual = Task { await service.refreshNow() }
        await manualRead.started()
        await service.cancelAdvisoryRefresh(requestID: requestID)
        await admission.release()
        await advisory.value
        await manualRead.release()
        await manual.value
        let cached = await service.latestSnapshot()
        let count = await reads.count
        XCTAssertEqual(cached, manualValue)
        XCTAssertEqual(count, 2, "Only startup and the still-authorized manual read")
        await service.shutdown()
        withExtendedLifetime(stream) {}
    }

    private actor Gate {
        private var waiting: CheckedContinuation<Bool, Never>?
        private var hasStarted = false
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        func wait() async -> Bool {
            hasStarted = true
            startWaiters.forEach { $0.resume() }
            startWaiters.removeAll()
            return await withCheckedContinuation { waiting = $0 }
        }

        func started() async {
            if hasStarted { return }
            await withCheckedContinuation { startWaiters.append($0) }
        }

        func release() {
            waiting?.resume(returning: true)
            waiting = nil
        }
    }

    private actor Counter {
        var count = 0
        func increment() {
            count += 1
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) {
            self.date = date
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return date
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            date = date.addingTimeInterval(seconds)
        }
    }
}
