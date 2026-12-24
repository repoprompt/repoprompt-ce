import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class MCPToolEffectAdmissionTests: XCTestCase {
    /// The back-deployed TaskLocal.withValue path must bind a single reference (#1039).
    func testEffectAdmissionTaskLocalStoresOneOptionalClassReference() {
        func checkReference(_ local: TaskLocal<(some AnyObject & Sendable)?>) {
            XCTAssertEqual(MemoryLayout.size(ofValue: local.get()), MemoryLayout<UnsafeRawPointer>.size)
        }
        checkReference(MCPToolEffectAdmission.$current)
    }

    func testCallThatNeverReachedItsBodyFailsAloneAndCannotTakeEffectLate() async throws {
        let admission = makeAdmission()
        let probe = EffectProbe()
        let settled = expectation(description: "late operation settled")
        do {
            _ = try await run(admission, probe: probe, onDetached: { settlement in
                XCTAssertEqual(settlement, .cancellation)
                settled.fulfill()
            }) {
                try admission.enterHost()
                admission.deferToClaim()
                await probe.hold()
                try admission.claim()
                await probe.recordEffect()
            }
            XCTFail("An expired call must not succeed")
        } catch {
            XCTAssertEqual(error as? MCPToolExecutionWatchdogError, .executionNotStarted)
        }
        await probe.release()
        await fulfillment(of: [settled], timeout: 5)
        let effects = await probe.effects
        XCTAssertEqual(effects, 0)
    }

    func testClaimedBodyStillForcesDisconnect() async {
        let admission = makeAdmission()
        let probe = EffectProbe()
        await assertForcesDisconnect(admission, probe: probe) {
            try admission.enterHost()
            admission.deferToClaim()
            try admission.claim()
            await probe.hold()
        }
    }

    func testBindingWithoutDeclaredBoundaryStillForcesDisconnect() async {
        let admission = makeAdmission()
        let probe = EffectProbe()
        await assertForcesDisconnect(admission, probe: probe) {
            try admission.enterHost()
            await probe.hold()
        }
    }

    func testBoundaryCanBeDeferredOnlyOnceAndNeverAfterClaim() throws {
        let admission = makeAdmission()
        try admission.enterHost()
        admission.deferToClaim()
        try admission.enterHost()
        // A nested binding inside the same invocation must not reopen the boundary.
        admission.deferToClaim()
        XCTAssertFalse(admission.expireIfUnclaimed())

        let claimed = makeAdmission()
        try claimed.enterHost()
        try claimed.claim()
        claimed.deferToClaim()
        XCTAssertFalse(claimed.expireIfUnclaimed())
        XCTAssertNoThrow(try claimed.claim())
    }

    func testCancellationBetweenHostEntryAndDeferralCannotReopenAdmission() throws {
        let admission = makeAdmission()
        try admission.enterHost()
        admission.revokeForRequestCancellation()
        admission.deferToClaim()
        XCTAssertThrowsError(try admission.claim())
        XCTAssertFalse(admission.expireIfUnclaimed())
    }

    func testConcurrentClaimAndExpiryHaveExactlyOneWinner() async {
        for _ in 0 ..< 500 {
            let admission = makeAdmission()
            async let claimed = Task.detached { (try? admission.claim()) != nil }.value
            async let expired = Task.detached { admission.expireIfUnclaimed() }.value
            let outcome = await (claimed, expired)
            XCTAssertNotEqual(outcome.0, outcome.1)
        }
    }

    func testRequestCancellationRevokesAnUnclaimedBody() async {
        let admission = makeAdmission()
        let probe = EffectProbe()
        let settled = expectation(description: "cancelled operation settled")
        let request = Task {
            // Neither timer fires: request cancellation is the only thing that ends this call.
            try await MCPToolExecutionWatchdog.execute(
                deadline: .seconds(30), cancellationGrace: .seconds(5), effectAdmission: admission,
                environment: .init(now: { .zero }, sleep: { _ in try await Task.sleep(for: .seconds(3600)) }),
                onAbandonedSettlement: { _ in settled.fulfill() }
            ) {
                try admission.enterHost()
                admission.deferToClaim()
                await probe.hold()
                try admission.claim()
                await probe.recordEffect()
            }
        }
        await probe.waitUntilHeld()
        request.cancel()
        _ = await request.result
        await probe.release()
        await fulfillment(of: [settled], timeout: 5)
        let effects = await probe.effects
        XCTAssertEqual(effects, 0)
    }

    func testUnsettledWithdrawalsAreBoundedPerConnectionAndRecoverOnSettlement() {
        let ledger = MCPWithdrawnCallLedger(limitPerConnection: 2)
        let connection = UUID()
        let withdrawn = (0 ..< 2).map { _ in MCPToolEffectAdmission(ledger: ledger, connectionID: connection) }
        XCTAssertTrue(withdrawn.allSatisfy { $0.expireIfUnclaimed() })

        let overLimit = MCPToolEffectAdmission(ledger: ledger, connectionID: connection)
        XCTAssertFalse(overLimit.expireIfUnclaimed(), "Past the limit the connection is severed as before")
        XCTAssertThrowsError(try overLimit.claim())
        let other = MCPToolEffectAdmission(ledger: ledger, connectionID: UUID())
        XCTAssertTrue(other.expireIfUnclaimed())
        other.operationDidSettle()

        withdrawn[0].operationDidSettle()
        withdrawn[0].operationDidSettle()
        XCTAssertEqual(ledger.unsettledCount(connection), 1)
        XCTAssertFalse(overLimit.expireIfUnclaimed(), "A disconnected call cannot re-enter after capacity recovers")
        let next = MCPToolEffectAdmission(ledger: ledger, connectionID: connection)
        XCTAssertTrue(next.expireIfUnclaimed())
        withdrawn[1].operationDidSettle()
        next.operationDidSettle()
        XCTAssertEqual(ledger.unsettledCount(connection), 0)
    }

    func testOperationThatAlreadySettledHoldsNoReservation() {
        let ledger = MCPWithdrawnCallLedger(limitPerConnection: 1)
        let connection = UUID()
        let admission = MCPToolEffectAdmission(ledger: ledger, connectionID: connection)
        admission.operationDidSettle()
        XCTAssertTrue(admission.expireIfUnclaimed())
        XCTAssertEqual(ledger.unsettledCount(connection), 0)
    }

    private func makeAdmission() -> MCPToolEffectAdmission {
        MCPToolEffectAdmission(ledger: .init(), connectionID: UUID())
    }

    private func assertForcesDisconnect(
        _ admission: MCPToolEffectAdmission, probe: EffectProbe,
        operation: @escaping @Sendable () async throws -> Void
    ) async {
        do {
            _ = try await run(admission, probe: probe, operation: operation)
            XCTFail("An unresponsive body must escalate")
        } catch {
            XCTAssertEqual(error as? MCPToolExecutionWatchdogError, .cleanupUnresponsive)
        }
        await probe.release()
    }

    /// Both timers elapse once the operation is parked, so no wall-clock wait is involved.
    private func run(
        _ admission: MCPToolEffectAdmission, probe: EffectProbe,
        onDetached: @escaping @Sendable (MCPToolExecutionSettlement) async -> Void = { _ in },
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await MCPToolExecutionWatchdog.execute(
            deadline: .seconds(30), cancellationGrace: .seconds(5),
            cleanupDisposition: .forceDisconnect, effectAdmission: admission,
            environment: .init(now: { .zero }, sleep: { _ in await probe.waitUntilHeld() }),
            onDetachedSettlement: onDetached, operation: operation
        )
    }
}

private actor EffectProbe {
    private(set) var effects = 0
    private var isHeld = false
    private var isReleased = false
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var holder: CheckedContinuation<Void, Never>?

    func recordEffect() {
        effects += 1
    }

    func hold() async {
        isHeld = true
        heldWaiters.forEach { $0.resume() }
        heldWaiters.removeAll()
        // Deliberately ignores cancellation, like an actor hop onto a busy executor.
        if !isReleased { await withCheckedContinuation { holder = $0 } }
    }

    func waitUntilHeld() async {
        if !isHeld { await withCheckedContinuation { heldWaiters.append($0) } }
    }

    func release() {
        isReleased = true
        holder?.resume()
        holder = nil
    }
}
