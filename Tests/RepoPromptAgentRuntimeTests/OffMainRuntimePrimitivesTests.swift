import Foundation
import os
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class OffMainRuntimePrimitivesTests: XCTestCase {
    func testCodexSteerAckTrackerRunsOffMainActorAndHandlesCancellation() async {
        let tracker = CodexSteerAckTracker()

        // 1. Dispatch authorization + terminal state resolution off MainActor.
        let attemptID = await Task.detached {
            tracker.beginAttempt()
        }.value

        let authTask = Task.detached {
            await tracker.awaitDispatchAuthorization(attemptID: attemptID)
        }
        let terminalTask = Task.detached {
            await tracker.awaitTerminalState(attemptID: attemptID, timeoutSeconds: 5)
        }

        tracker.authorizeDispatch(attemptID: attemptID)
        let authorized = await authTask.value
        XCTAssertTrue(authorized)
        await Task.detached {
            tracker.resolve(attemptID: attemptID, state: .steerAccepted)
            // Late resolution after terminal settlement must be ignored (tombstone).
            tracker.resolve(attemptID: attemptID, state: .timedOut)
        }.value

        let terminal = await terminalTask.value
        XCTAssertEqual(terminal, .steerAccepted)

        // 2. Task cancellation resolves waiter as .cancelled without hopping to MainActor.
        let cancelAttemptID = tracker.beginAttempt()
        let cancelledWaiter = Task.detached {
            await tracker.awaitTerminalState(attemptID: cancelAttemptID, timeoutSeconds: 5)
        }
        #if DEBUG
            await waitForRegistration { tracker.test_observerCount(attemptID: cancelAttemptID) == 1 }
        #endif
        cancelledWaiter.cancel()
        let cancelledState = await cancelledWaiter.value
        XCTAssertEqual(cancelledState, .cancelled)
    }

    func testSettledReceiptSurvivesLateCancellationAndDuplicateDispatchIsRejected() async {
        let tracker = CodexSteerAckTracker()
        let attempt = tracker.beginAttempt()
        tracker.authorizeDispatch(attemptID: attempt)
        let accepted = await tracker.awaitDispatchAuthorization(attemptID: attempt)
        XCTAssertTrue(accepted)
        tracker.authorizeDispatch(attemptID: attempt)
        let duplicate = await tracker.awaitDispatchAuthorization(attemptID: attempt)
        XCTAssertFalse(duplicate)
        XCTAssertTrue(tracker.canDispatch(attemptID: attempt))

        let queueID = UUID()
        tracker.resolve(attemptID: attempt, state: .durablyQueued(queueID: queueID))
        XCTAssertFalse(tracker.canDispatch(attemptID: attempt))
        let receipt = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return await tracker.awaitTerminalState(attemptID: attempt)
        }.value
        XCTAssertEqual(receipt, .durablyQueued(queueID: queueID))
    }

    func testTerminalPruningNeverExpiresAnOpenAttempt() async {
        let tracker = CodexSteerAckTracker()
        let open = tracker.beginAttempt()
        let first = tracker.beginAttempt()
        tracker.resolve(attemptID: first, state: .steerAccepted)
        for _ in 0 ..< 512 {
            tracker.cancel(attemptID: tracker.beginAttempt())
        }
        tracker.resolve(attemptID: first, state: .timedOut)
        let expired = await tracker.awaitTerminalState(attemptID: first)
        guard case .stale = expired else { return XCTFail("A pruned attempt was resurrected") }
        tracker.resolve(attemptID: open, state: .startAccepted)
        let accepted = await tracker.awaitTerminalState(attemptID: open)
        XCTAssertEqual(accepted, .startAccepted)
    }

    func testCancelledTicketsAreSkippedEvenWhenTheirWaitersArriveLate() async {
        let gate = CodexDispatchSerialGate()
        let head = gate.issueTicket()
        let middle = gate.issueTicket()
        let last = gate.issueTicket()
        gate.cancel(middle)
        let cancelled = await gate.awaitTurn(middle)
        XCTAssertFalse(cancelled)
        gate.cancel(head)
        let stale = await gate.awaitTurn(head)
        XCTAssertFalse(stale)
        gate.cancel(middle)
        let admitted = await gate.awaitTurn(last)
        XCTAssertTrue(admitted)
        let duplicate = await gate.awaitTurn(last)
        XCTAssertFalse(duplicate)
        gate.finish(last)
    }

    func testCodexDispatchSerialGateEnforcesFIFOAndMiddleCancellationOffMainActor() async {
        let gate = CodexDispatchSerialGate()
        let t0 = gate.issueTicket()
        let t1 = gate.issueTicket()
        let t2 = gate.issueTicket()

        let order = OSAllocatedUnfairLock(initialState: [UInt64]())

        let first = Task.detached {
            let acquired = await gate.awaitTurn(t0)
            XCTAssertTrue(acquired)
            order.withLock { $0.append(t0) }
        }
        let middle = Task.detached {
            let acquired = await gate.awaitTurn(t1)
            XCTAssertFalse(acquired)
        }
        let third = Task.detached {
            let acquired = await gate.awaitTurn(t2)
            XCTAssertTrue(acquired)
            order.withLock { $0.append(t2) }
            gate.finish(t2)
        }

        await first.value
        #if DEBUG
            await waitForRegistration { gate.test_waitingTicketCount == 2 }
        #endif
        gate.cancel(t1)
        await middle.value
        gate.finish(t0)
        await third.value

        XCTAssertEqual(order.withLock { $0 }, [t0, t2])
    }

    func testAgentSessionSaveQueueCoalescesAndDrainsWaitersOffMainActor() async {
        let queue = AgentSessionSaveQueue()
        let sessionID = UUID()

        XCTAssertTrue(queue.begin(sessionID: sessionID))
        XCTAssertFalse(queue.begin(sessionID: sessionID))
        XCTAssertTrue(queue.hasPendingSave(sessionID: sessionID))

        let waiterFinished = OSAllocatedUnfairLock(initialState: false)
        let waiter = Task.detached {
            await queue.waitForInFlightSave(sessionID: sessionID)
            waiterFinished.withLock { $0 = true }
        }

        #if DEBUG
            await waitForRegistration { queue.test_waiterCount(sessionID: sessionID) == 1 }
            waiter.cancel()
            XCTAssertEqual(queue.test_waiterCount(sessionID: sessionID), 1)
            XCTAssertFalse(waiterFinished.withLock { $0 })
        #endif
        let needsFollowUp = await Task.detached {
            queue.finish(sessionID: sessionID)
        }.value

        await waiter.value
        XCTAssertTrue(needsFollowUp)
        XCTAssertTrue(waiterFinished.withLock { $0 })
        XCTAssertFalse(queue.hasPendingSave(sessionID: sessionID))
    }

    func testPerKeyTaskStoreReplacesAndCancelsOffMainActor() async {
        let store = PerKeyTaskStore<UUID>()
        let key = UUID()

        let oldRegistration = UUID()
        let (parked, release) = AsyncStream<Void>.makeStream()
        let barrier = Task { for await _ in parked {} }
        let firstTask = Task<Void, Never>.detached {
            // Delayed cleanup must run after the replacement even if already cancelled.
            await barrier.value
            store.remove(key, matching: oldRegistration)
        }
        let (work, finish) = AsyncStream<Void>.makeStream()
        let secondTask = Task<Void, Never>.detached {
            for await _ in work {}
        }
        defer { finish.finish() }

        store.set(key, registration: oldRegistration, task: firstTask)
        await Task.detached { store.set(key, task: secondTask) }.value
        release.finish()
        await firstTask.value

        XCTAssertTrue(firstTask.isCancelled)
        XCTAssertFalse(secondTask.isCancelled)
        XCTAssertTrue(store.hasTask(for: key))
        store.cancelAll()
        XCTAssertTrue(secondTask.isCancelled)
        XCTAssertFalse(store.hasTask(for: key))
    }

    func testConcurrentAccountingClaimsOneRowPerTab() async {
        let state = ACPToolCorrelationState()
        let tab = UUID()
        let other = UUID()
        let row = UUID()
        let wins = await withTaskGroup(of: Int.self) { group in
            for _ in 0 ..< 32 {
                group.addTask { state.claimAccountedAntigravitySelfNoopRow(row, tabID: tab) ? 1 : 0 }
            }
            var wins = 0
            for await result in group {
                wins += result
            }
            return wins
        }
        XCTAssertEqual(wins, 1)
        XCTAssertTrue(state.claimAccountedAntigravitySelfNoopRow(row, tabID: other))
        state.reset(for: tab)
        XCTAssertTrue(state.claimAccountedAntigravitySelfNoopRow(row, tabID: tab))
        XCTAssertFalse(state.claimAccountedAntigravitySelfNoopRow(row, tabID: other))
    }

    func testACPToolCorrelationStateRunsSafelyOffMainActor() async {
        let correlation = ACPToolCorrelationState()
        let tabID = UUID()
        let trackerID = UUID()
        let providerID = UUID()

        await Task.detached {
            correlation.recordTrackerInvocation(trackerID, tabID: tabID)
            correlation.recordProviderInvocationSeen(providerID, tabID: tabID)
            correlation.recordProviderInvocation(providerID, forTrackerInvocationID: trackerID, tabID: tabID)
            correlation.recordProviderPlaceholderInvocationIfNeeded(providerID, argsJSON: "{}", tabID: tabID)
        }.value

        XCTAssertEqual(correlation.providerInvocation(forTrackerInvocationID: trackerID, tabID: tabID), providerID)
        XCTAssertTrue(correlation.isProviderPlaceholderInvocation(providerID, tabID: tabID))

        await Task.detached {
            correlation.reset(for: tabID)
        }.value
        XCTAssertNil(correlation.providerInvocation(forTrackerInvocationID: trackerID, tabID: tabID))
        XCTAssertFalse(correlation.isProviderPlaceholderInvocation(providerID, tabID: tabID))
    }

    func testManagedSteerSinkAndDispatchObservationResolveOnceOffMainActor() async {
        let sink = AgentSessionLinkManagedSteerSink()
        let itemID = UUID()
        let waiter = Task.detached {
            await sink.awaitOutcome(timeoutSeconds: 5)
        }

        await Task.detached {
            sink.noteAppended(itemID: itemID)
            sink.resolve(.delivered(.steered))
            sink.resolve(.notAccepted(message: "late ignored"))
        }.value

        let outcome = await waiter.value
        XCTAssertEqual(sink.appendedItemID, itemID)
        XCTAssertEqual(outcome, .delivered(.steered))

        let observation = AgentRunDispatchObservation()
        let obsWaiter = Task.detached {
            await observation.outcome()
        }
        await Task.detached {
            observation.beginAttempt()
            observation.finish()
        }.value
        let obsOutcome = await obsWaiter.value
        XCTAssertEqual(obsOutcome, .unconfirmed)
    }

    #if DEBUG
        func testMultipleObserversReceiveTheFirstProviderResult() async {
            let tracker = CodexSteerAckTracker()
            let id = tracker.beginAttempt()
            let sink = AgentSessionLinkManagedSteerSink()
            let receipts = (0 ..< 2).map { _ in
                Task.detached { await tracker.awaitTerminalState(attemptID: id, timeoutSeconds: 10) }
            }
            let outcomes = (0 ..< 2).map { _ in
                Task.detached { await sink.awaitOutcome(timeoutSeconds: 10) }
            }
            await waitForRegistration {
                tracker.test_observerCount(attemptID: id) == 2 && sink.test_observerCount == 2
            }
            tracker.resolve(attemptID: id, state: .steerAccepted)
            sink.resolve(.delivered(.steered))
            for receipt in receipts {
                let result = await receipt.value
                XCTAssertEqual(result, .steerAccepted)
            }
            for outcome in outcomes {
                let result = await outcome.value
                XCTAssertEqual(result, .delivered(.steered))
            }
        }

        private func waitForRegistration(
            file: StaticString = #filePath, line: UInt = #line, until registered: () -> Bool
        ) async {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !registered() {
                guard ContinuousClock.now < deadline else {
                    return XCTFail("Waiters did not register", file: file, line: line)
                }
                await Task.yield()
            }
        }
    #endif

    func testRoutingProfileStoreAndQuietLedgerRunOffMainActor() async {
        let store = RoutingProfileStore()
        let digest = await Task.detached {
            store.snapshot().digest
        }.value
        XCTAssertFalse(digest.isEmpty)

        let valid = await Task.detached {
            let ledger = AgentRunQuietLedger()
            XCTAssertTrue(AgentRunQuietLedger.isValidCorrelationString("corr-123"))
            XCTAssertFalse(AgentRunQuietLedger.isValidCorrelationString(" bad "))
            return ledger.hostMarkerIDs.isEmpty
        }.value
        XCTAssertTrue(valid)
    }
}
