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

        await Task.detached {
            tracker.authorizeDispatch(attemptID: attemptID)
            tracker.resolve(attemptID: attemptID, state: .steerAccepted)
            // Late resolution after terminal settlement must be ignored (tombstone).
            tracker.resolve(attemptID: attemptID, state: .timedOut)
        }.value

        let authorized = await authTask.value
        let terminal = await terminalTask.value
        XCTAssertTrue(authorized)
        XCTAssertEqual(terminal, .steerAccepted)

        // 2. Task cancellation resolves waiter as .cancelled without hopping to MainActor.
        let cancelAttemptID = tracker.beginAttempt()
        let cancelledWaiter = Task.detached {
            await tracker.awaitTerminalState(attemptID: cancelAttemptID, timeoutSeconds: 5)
        }
        await Task.yield()
        cancelledWaiter.cancel()
        let cancelledState = await cancelledWaiter.value
        XCTAssertEqual(cancelledState, .cancelled)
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

        await Task.yield()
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

        let firstTask = Task<Void, Never>.detached {
            _ = try? await Task.sleep(for: .seconds(60))
        }
        let secondTask = Task<Void, Never>.detached {
            _ = try? await Task.sleep(for: .seconds(60))
        }

        await Task.detached {
            store.set(key, task: firstTask)
            XCTAssertTrue(store.hasTask(for: key))
            store.set(key, task: secondTask)
        }.value

        XCTAssertTrue(firstTask.isCancelled)
        XCTAssertFalse(secondTask.isCancelled)

        await Task.detached {
            store.cancelAll()
        }.value
        XCTAssertTrue(secondTask.isCancelled)
        XCTAssertFalse(store.hasTask(for: key))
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
