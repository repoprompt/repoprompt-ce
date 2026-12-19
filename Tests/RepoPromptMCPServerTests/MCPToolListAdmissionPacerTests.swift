import Foundation
import os
@testable import RepoPromptMCPServer
import XCTest

final class MCPToolListAdmissionPacerTests: XCTestCase {
    private final class VirtualPacerClock: Sendable {
        private struct Sleeper {
            let id: UUID
            let duration: Duration
            let wakeAt: Duration
            let continuation: CheckedContinuation<Void, Error>
        }

        private struct State {
            var now: Duration = .zero
            var sleepers: [Sleeper] = []
            var registering = Set<UUID>()
            var cancelledBeforeRegister = Set<UUID>()
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var pacerClock: MCPToolListAdmissionPacer.Clock {
            MCPToolListAdmissionPacer.Clock(
                now: { self.currentTime() },
                sleep: { try await self.sleep(for: $0) }
            )
        }

        func currentTime() -> Duration {
            state.withLock { $0.now }
        }

        func waitUntilSleeperCount(atLeast target: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while state.withLock({ $0.sleepers.count }) < target {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    let count = state.withLock { $0.sleepers.count }
                    throw PacerWaitTimeout(expected: target, actual: count)
                }
                await Task.yield()
            }
        }

        func sleep(for duration: Duration) async throws {
            try Task.checkCancellation()
            let id = UUID()
            _ = state.withLock { $0.registering.insert(id) }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let cancelled = state.withLock { state -> Bool in
                        state.registering.remove(id)
                        if state.cancelledBeforeRegister.remove(id) != nil {
                            return true
                        }
                        state.sleepers.append(
                            Sleeper(
                                id: id,
                                duration: duration,
                                wakeAt: state.now + duration,
                                continuation: continuation
                            )
                        )
                        return false
                    }
                    if cancelled {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                let removed = state.withLock { state -> Sleeper? in
                    if state.registering.contains(id) {
                        state.cancelledBeforeRegister.insert(id)
                        return nil
                    }
                    guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                        return nil
                    }
                    return state.sleepers.remove(at: index)
                }
                removed?.continuation.resume(throwing: CancellationError())
            }
        }

        func advance(by delta: Duration) {
            let due = state.withLock { state -> [Sleeper] in
                state.now += delta
                let now = state.now
                var woken: [Sleeper] = []
                var pending: [Sleeper] = []
                for sleeper in state.sleepers {
                    if sleeper.wakeAt <= now {
                        woken.append(sleeper)
                    } else {
                        pending.append(sleeper)
                    }
                }
                state.sleepers = pending
                return woken
            }
            for sleeper in due {
                sleeper.continuation.resume()
            }
        }
    }

    private struct PacerWaitTimeout: Error {
        let expected: Int
        let actual: Int
    }

    private func waitUntilQueued(
        _ pacer: MCPToolListAdmissionPacer,
        equals expectedCount: Int
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while pacer.diagnostics().queuedWaiterCount != expectedCount {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw PacerWaitTimeout(expected: expectedCount, actual: pacer.diagnostics().queuedWaiterCount)
            }
            await Task.yield()
        }
    }

    func testThreeSimultaneousStartsAdmitImmediateThenHundredMillisecondSpacing() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)
        XCTAssertEqual(clock.currentTime(), .zero)

        let secondResult = OSAllocatedUnfairLock(initialState: (MCPToolListAdmissionPacer.Outcome?, Duration?)(nil, nil))
        let thirdResult = OSAllocatedUnfairLock(initialState: (MCPToolListAdmissionPacer.Outcome?, Duration?)(nil, nil))

        let task2 = Task {
            let outcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
            secondResult.withLock { $0 = (outcome, clock.currentTime()) }
        }
        try await waitUntilQueued(pacer, equals: 1)

        let task3 = Task {
            let outcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
            thirdResult.withLock { $0 = (outcome, clock.currentTime()) }
        }
        try await waitUntilQueued(pacer, equals: 2)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        clock.advance(by: .milliseconds(100))
        await task2.value
        let r2 = secondResult.withLock { $0 }
        XCTAssertEqual(r2.0, .paced)
        XCTAssertEqual(r2.1, .milliseconds(100))

        try await clock.waitUntilSleeperCount(atLeast: 1)
        clock.advance(by: .milliseconds(100))
        await task3.value
        let r3 = thirdResult.withLock { $0 }
        XCTAssertEqual(r3.0, .paced)
        XCTAssertEqual(r3.1, .milliseconds(200))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.immediateAdmissions, 1)
        XCTAssertEqual(diag.pacedAdmissions, 2)
        XCTAssertEqual(diag.overflowBypasses, 0)
        XCTAssertEqual(diag.maxWaitBypasses, 0)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testFifteenSimultaneousStartsAdmitFirstImmediateAndLastAtOnePointFourSeconds() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let recorded = OSAllocatedUnfairLock(
            initialState: [(index: Int, outcome: MCPToolListAdmissionPacer.Outcome, at: Duration)]()
        )

        let firstOutcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
        recorded.withLock { $0.append((0, firstOutcome, clock.currentTime())) }

        var tasks: [Task<Void, Never>] = []
        for idx in 1 ..< 15 {
            let task = Task {
                let outcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
                recorded.withLock { $0.append((idx, outcome, clock.currentTime())) }
            }
            tasks.append(task)
            try await waitUntilQueued(pacer, equals: idx)
        }

        for step in 1 ..< 15 {
            try await clock.waitUntilSleeperCount(atLeast: 1)
            clock.advance(by: .milliseconds(100))
            await tasks[step - 1].value
        }

        let entries = recorded.withLock { $0 }
        XCTAssertEqual(entries.count, 15)
        XCTAssertEqual(entries[0].index, 0)
        XCTAssertEqual(entries[0].outcome, .immediate)
        XCTAssertEqual(entries[0].at, .zero)
        for idx in 1 ..< 15 {
            XCTAssertEqual(entries[idx].index, idx)
            XCTAssertEqual(entries[idx].outcome, .paced)
            XCTAssertEqual(entries[idx].at, .milliseconds(idx * 100))
        }
        XCTAssertEqual(entries.last?.at, .milliseconds(1400))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.immediateAdmissions, 1)
        XCTAssertEqual(diag.pacedAdmissions, 14)
        XCTAssertEqual(diag.overflowBypasses, 0)
        XCTAssertEqual(diag.maxWaitBypasses, 0)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testCancelMiddleWaiterDropsCleanlyWithoutConsumingSpacingSlot() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)

        let task2 = Task {
            await pacer.acquire(connectionID: UUID(), runID: UUID())
        }
        try await waitUntilQueued(pacer, equals: 1)

        let thirdAt = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let task3 = Task { () -> MCPToolListAdmissionPacer.Outcome in
            let outcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
            thirdAt.withLock { $0 = clock.currentTime() }
            return outcome
        }
        try await waitUntilQueued(pacer, equals: 2)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        task2.cancel()
        let outcome2 = await task2.value
        XCTAssertEqual(outcome2, .cancelled)
        XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

        clock.advance(by: .milliseconds(100))
        let outcome3 = await task3.value
        XCTAssertEqual(outcome3, .paced)
        XCTAssertEqual(thirdAt.withLock { $0 }, .milliseconds(100))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.cancelledWaiters, 1)
        XCTAssertEqual(diag.pacedAdmissions, 1)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testDisconnectAndTurnCancelDropWaitersWithoutConsumingSpacingSlot() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        _ = await pacer.acquire(connectionID: UUID(), runID: UUID())

        let disconnectedConn = UUID()
        let cancelledRun = UUID()
        let survivorConn = UUID()
        let survivorRun = UUID()

        let taskDisconnected = Task {
            await pacer.acquire(connectionID: disconnectedConn, runID: UUID())
        }
        try await waitUntilQueued(pacer, equals: 1)

        let taskTurnCancelled = Task {
            await pacer.acquire(connectionID: UUID(), runID: cancelledRun)
        }
        try await waitUntilQueued(pacer, equals: 2)

        let survivorAt = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let taskSurvivor = Task { () -> MCPToolListAdmissionPacer.Outcome in
            let outcome = await pacer.acquire(connectionID: survivorConn, runID: survivorRun)
            survivorAt.withLock { $0 = clock.currentTime() }
            return outcome
        }
        try await waitUntilQueued(pacer, equals: 3)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        pacer.dropWaiters(connectionID: disconnectedConn)
        pacer.dropWaiters(runID: cancelledRun)

        let outcomeDisconnected = await taskDisconnected.value
        let outcomeTurnCancelled = await taskTurnCancelled.value
        XCTAssertEqual(outcomeDisconnected, .dropped)
        XCTAssertEqual(outcomeTurnCancelled, .dropped)
        XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

        clock.advance(by: .milliseconds(100))
        let outcomeSurvivor = await taskSurvivor.value
        XCTAssertEqual(outcomeSurvivor, .paced)
        XCTAssertEqual(survivorAt.withLock { $0 }, .milliseconds(100))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.droppedWaiters, 2)
        XCTAssertEqual(diag.pacedAdmissions, 1)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testOverflowAboveFifteenQueuedProceedsImmediatelyAndIncrementsDiagnostics() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)

        var queuedTasks: [Task<MCPToolListAdmissionPacer.Outcome, Never>] = []
        for idx in 1 ... 15 {
            let task = Task {
                await pacer.acquire(connectionID: UUID(), runID: UUID())
            }
            queuedTasks.append(task)
            try await waitUntilQueued(pacer, equals: idx)
        }

        // 17th concurrent arrival exceeds the 15-waiter queue bound and bypasses without failing.
        let overflowOutcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(overflowOutcome, .overflowBypass)
        XCTAssertEqual(clock.currentTime(), .zero)
        XCTAssertEqual(pacer.diagnostics().overflowBypasses, 1)
        XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 15)

        for idx in 0 ..< 15 {
            try await clock.waitUntilSleeperCount(atLeast: 1)
            clock.advance(by: .milliseconds(100))
            let outcome = await queuedTasks[idx].value
            XCTAssertEqual(outcome, .paced)
        }

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.immediateAdmissions, 1)
        XCTAssertEqual(diag.pacedAdmissions, 15)
        XCTAssertEqual(diag.overflowBypasses, 1)
        XCTAssertEqual(diag.maxWaitBypasses, 0)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testMaxWaitExpiryProceedsNormallyAndIncrementsDiagnostics() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)

        var queuedTasks: [Task<MCPToolListAdmissionPacer.Outcome, Never>] = []
        for idx in 1 ... 15 {
            let task = Task {
                await pacer.acquire(connectionID: UUID(), runID: UUID())
            }
            queuedTasks.append(task)
            try await waitUntilQueued(pacer, equals: idx)
        }

        // Introduce 50 ms scheduling drift on the first paced wakeup so slot #15 falls at 1550 ms,
        // past waiter #15's 1500 ms max-wait bound.
        try await clock.waitUntilSleeperCount(atLeast: 1)
        clock.advance(by: .milliseconds(150))
        let firstQueuedOutcome = await queuedTasks[0].value
        XCTAssertEqual(firstQueuedOutcome, .paced)

        for idx in 1 ..< 14 {
            try await clock.waitUntilSleeperCount(atLeast: 1)
            clock.advance(by: .milliseconds(100))
            let outcome = await queuedTasks[idx].value
            XCTAssertEqual(outcome, .paced)
        }

        // Clock is now at 1450 ms; nextEligibleAt is 1550 ms, while waiter #15's deadline is 1500 ms.
        XCTAssertEqual(clock.currentTime(), .milliseconds(1450))
        try await clock.waitUntilSleeperCount(atLeast: 1)
        clock.advance(by: .milliseconds(50))
        let expiredOutcome = await queuedTasks[14].value
        XCTAssertEqual(expiredOutcome, .maxWaitBypass)
        XCTAssertEqual(clock.currentTime(), .milliseconds(1500))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.immediateAdmissions, 1)
        XCTAssertEqual(diag.pacedAdmissions, 14)
        XCTAssertEqual(diag.maxWaitBypasses, 1)
        XCTAssertEqual(diag.overflowBypasses, 0)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testSimultaneousReleaseAndCancellationLeavesConsistentDiagnostics() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        _ = await pacer.acquire(connectionID: UUID(), runID: UUID())

        let task2 = Task {
            await pacer.acquire(connectionID: UUID(), runID: UUID())
        }
        try await waitUntilQueued(pacer, equals: 1)
        let task3 = Task {
            await pacer.acquire(connectionID: UUID(), runID: UUID())
        }
        try await waitUntilQueued(pacer, equals: 2)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        // Race cancellation of task2 with the 100 ms slot advance.
        task2.cancel()
        clock.advance(by: .milliseconds(100))
        let outcome2 = await task2.value
        XCTAssertTrue(outcome2 == .cancelled || outcome2 == .paced)

        if outcome2 == .paced {
            try await clock.waitUntilSleeperCount(atLeast: 1)
            clock.advance(by: .milliseconds(100))
        }
        let outcome3 = await task3.value
        XCTAssertEqual(outcome3, .paced)

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.queuedWaiterCount, 0)
        XCTAssertEqual(diag.immediateAdmissions + diag.pacedAdmissions + diag.cancelledWaiters, 3)
    }

    func testPreSuspensionReserveIsDroppedSynchronouslyBeforeWaitWithoutConsumingSlot() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)

        let droppedConn = UUID()
        let droppedRun = UUID()
        let reservation = pacer.reserve(connectionID: droppedConn, runID: droppedRun)
        guard case let .pending(ticket) = reservation else {
            return XCTFail("Expected pending reservation, got \(reservation)")
        }

        let survivorAt = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let survivorTask = Task { () -> MCPToolListAdmissionPacer.Outcome in
            let outcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
            survivorAt.withLock { $0 = clock.currentTime() }
            return outcome
        }
        try await waitUntilQueued(pacer, equals: 1)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        // Drop synchronously BEFORE wait(for: ticket) is ever entered.
        pacer.dropWaiters(connectionID: droppedConn)
        XCTAssertEqual(pacer.diagnostics().droppedWaiters, 1)

        let droppedOutcome = await pacer.wait(for: ticket)
        XCTAssertEqual(droppedOutcome, .dropped)

        // Survivor claims the 100 ms slot directly without losing a spacing slot.
        clock.advance(by: .milliseconds(100))
        let survivorOutcome = await survivorTask.value
        XCTAssertEqual(survivorOutcome, .paced)
        XCTAssertEqual(survivorAt.withLock { $0 }, .milliseconds(100))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.immediateAdmissions, 1)
        XCTAssertEqual(diag.pacedAdmissions, 1)
        XCTAssertEqual(diag.droppedWaiters, 1)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testClaimedTicketCannotReplaceTheFirstWaiter() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }
        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)
        guard case let .pending(ticket) = pacer.reserve(connectionID: UUID(), runID: UUID()) else {
            return XCTFail("Expected a paced reservation")
        }

        let original = Task { await pacer.wait(for: ticket) }
        defer { original.cancel() }
        try await waitUntilQueued(pacer, equals: 1)
        try await clock.waitUntilSleeperCount(atLeast: 1)
        let duplicate = await pacer.wait(for: ticket)
        XCTAssertEqual(duplicate, .dropped)
        XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)
        clock.advance(by: .milliseconds(100))
        let result = await original.value
        XCTAssertEqual(result, .paced)
        XCTAssertEqual(pacer.diagnostics().pacedAdmissions, 1)
    }

    func testReverseContinuationAttachmentPreservesStrictReserveFIFOOrder() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)
        XCTAssertEqual(clock.currentTime(), .zero)

        let reservationA = pacer.reserve(connectionID: UUID(), runID: UUID())
        guard case let .pending(ticketA) = reservationA else {
            return XCTFail("Expected pending reservation A, got \(reservationA)")
        }
        let reservationB = pacer.reserve(connectionID: UUID(), runID: UUID())
        guard case let .pending(ticketB) = reservationB else {
            return XCTFail("Expected pending reservation B, got \(reservationB)")
        }

        let resultA = OSAllocatedUnfairLock(initialState: (MCPToolListAdmissionPacer.Outcome?, Duration?)(nil, nil))
        let resultB = OSAllocatedUnfairLock(initialState: (MCPToolListAdmissionPacer.Outcome?, Duration?)(nil, nil))

        // Attach B before A while both reservations precede the t=100 ms slot.
        let taskB = Task {
            let outcome = await pacer.wait(for: ticketB)
            resultB.withLock { $0 = (outcome, clock.currentTime()) }
        }
        try await waitUntilQueued(pacer, equals: 1)

        let taskA = Task {
            let outcome = await pacer.wait(for: ticketA)
            resultA.withLock { $0 = (outcome, clock.currentTime()) }
        }
        try await waitUntilQueued(pacer, equals: 2)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        clock.advance(by: .milliseconds(100))
        await taskA.value
        let outcomeA = resultA.withLock { $0 }
        XCTAssertEqual(outcomeA.0, .paced)
        XCTAssertEqual(outcomeA.1, .milliseconds(100))
        XCTAssertNil(resultB.withLock { $0.0 })
        XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 1)

        try await clock.waitUntilSleeperCount(atLeast: 1)
        clock.advance(by: .milliseconds(100))
        await taskB.value
        let outcomeB = resultB.withLock { $0 }
        XCTAssertEqual(outcomeB.0, .paced)
        XCTAssertEqual(outcomeB.1, .milliseconds(200))

        let diag = pacer.diagnostics()
        XCTAssertEqual(diag.immediateAdmissions, 1)
        XCTAssertEqual(diag.pacedAdmissions, 2)
        XCTAssertEqual(diag.overflowBypasses, 0)
        XCTAssertEqual(diag.maxWaitBypasses, 0)
        XCTAssertEqual(diag.queuedWaiterCount, 0)
    }

    func testExpiredReservationReturnsMaxWaitBypassWithoutConsumingNextSlot() async {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        let first = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(first, .immediate)
        XCTAssertEqual(clock.currentTime(), .zero)

        let reservation = pacer.reserve(connectionID: UUID(), runID: UUID())
        guard case let .pending(ticket) = reservation else {
            return XCTFail("Expected pending reservation, got \(reservation)")
        }

        // Advance past the 1500 ms max-wait deadline before wait(for:) attaches.
        clock.advance(by: .milliseconds(1600))
        let expiredOutcome = await pacer.wait(for: ticket)
        XCTAssertEqual(expiredOutcome, .maxWaitBypass)

        let diagAfterBypass = pacer.diagnostics()
        XCTAssertEqual(diagAfterBypass.immediateAdmissions, 1)
        XCTAssertEqual(diagAfterBypass.pacedAdmissions, 0)
        XCTAssertEqual(diagAfterBypass.maxWaitBypasses, 1)
        XCTAssertEqual(diagAfterBypass.queuedWaiterCount, 0)

        // The expired reservation must not have consumed or delayed the next admission slot.
        let subsequentOutcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(subsequentOutcome, .immediate)
        XCTAssertEqual(clock.currentTime(), .milliseconds(1600))

        let finalDiag = pacer.diagnostics()
        XCTAssertEqual(finalDiag.immediateAdmissions, 2)
        XCTAssertEqual(finalDiag.pacedAdmissions, 0)
        XCTAssertEqual(finalDiag.maxWaitBypasses, 1)
        XCTAssertEqual(finalDiag.queuedWaiterCount, 0)
    }

    func testExpiredUnattachedHeadWakesPumpAtHeadDeadlineToReleaseAttachedFollower() async throws {
        let clock = VirtualPacerClock()
        let pacer = MCPToolListAdmissionPacer(clock: clock.pacerClock)
        defer { pacer.dropAllWaiters() }

        // Anchor consumes immediate slot at t=0.
        let anchor = await pacer.acquire(connectionID: UUID(), runID: UUID())
        XCTAssertEqual(anchor, .immediate)
        XCTAssertEqual(clock.currentTime(), .zero)

        // Reserve unattached head A at t=0 (deadline t=1500 ms).
        let reservationA = pacer.reserve(connectionID: UUID(), runID: UUID())
        guard case let .pending(ticketA) = reservationA else {
            return XCTFail("Expected pending reservation A, got \(reservationA)")
        }

        // Advance to t=500 ms and attach follower B (deadline t=2000 ms).
        clock.advance(by: .milliseconds(500))
        let resultB = OSAllocatedUnfairLock(initialState: (MCPToolListAdmissionPacer.Outcome?, Duration?)(nil, nil))
        let taskB = Task {
            let outcome = await pacer.acquire(connectionID: UUID(), runID: UUID())
            resultB.withLock { $0 = (outcome, clock.currentTime()) }
        }
        try await waitUntilQueued(pacer, equals: 1)
        try await clock.waitUntilSleeperCount(atLeast: 1)

        // Advancing to A's t=1500 ms deadline must prune expired unattached A and immediately
        // release attached follower B as .paced at t=1500 ms (not delayed to t=1900/2000 ms).
        clock.advance(by: .milliseconds(1000))
        await taskB.value
        let outcomeB = resultB.withLock { $0 }
        XCTAssertEqual(outcomeB.0, .paced)
        XCTAssertEqual(outcomeB.1, .milliseconds(1500))
        XCTAssertEqual(pacer.diagnostics().maxWaitBypasses, 1)
        XCTAssertEqual(pacer.diagnostics().queuedWaiterCount, 0)

        // Advancing to t=1900 ms and attaching A must deliver .maxWaitBypass without double-counting.
        clock.advance(by: .milliseconds(400))
        let outcomeA = await pacer.wait(for: ticketA)
        XCTAssertEqual(outcomeA, .maxWaitBypass)

        let finalDiag = pacer.diagnostics()
        XCTAssertEqual(finalDiag.immediateAdmissions, 1)
        XCTAssertEqual(finalDiag.pacedAdmissions, 1)
        XCTAssertEqual(finalDiag.maxWaitBypasses, 1)
        XCTAssertEqual(finalDiag.queuedWaiterCount, 0)
    }
}
