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

    func testRoutingProfileStoreRunsOffMainActor() async {
        let store = RoutingProfileStore()
        let digest = await Task.detached {
            store.snapshot().digest
        }.value
        XCTAssertFalse(digest.isEmpty)
    }

    func testWorktreeReleaseAfterBlockedOpenRecoversTheCreatorsRevisionBeforeSaving() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OwnershipRecovery-\(UUID())")
        let file = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let database = directory.appendingPathComponent("blocked.sqlite")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let creator = UUID(), releaser = UUID(), scope = UUID()
        let created = Date(timeIntervalSince1970: 50)
        let released = Date(timeIntervalSince1970: 100)
        let legacy = ["saved", "rebound"].map {
            WorktreeOwnershipRecord(worktreeID: $0, path: "/old/\($0)", createdBySessionID: creator, delegationScopeID: scope, createdAt: created)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let detached = WorktreeOwnershipRecord(
            worktreeID: "detached", path: "/detached", createdBySessionID: creator, delegationScopeID: scope,
            createdAt: created, releasedAt: created, releasedBySessionID: creator
        )
        try encoder.encode(WorktreeOwnershipDocument(version: 1, worktrees: legacy + [detached])).write(to: file)

        let commits = OSAllocatedUnfairLock(initialState: 0)
        let store = WorktreeOwnershipStore(beforeCommit: { commits.withLock { $0 += 1 } })
        await store.bootstrap(fileURL: file, backupsDirectoryURL: nil, databaseURL: database)
        guard case .blocked = store.loadState else { return XCTFail("The directory must prevent opening SQLite") }
        store.clearReleased(worktreeID: "detached")
        store.clearReleased(worktreeID: "untracked")
        store.clearReleased(worktreeID: "saved")
        store.markReleased(legacy.map { row in
            AgentSessionWorktreeBindingSummary(
                id: row.worktreeID, repositoryID: "repo", repoKey: "repo", logicalRootPath: "/repo",
                worktreeID: row.worktreeID, worktreeRootPath: "/new/\(row.worktreeID)", boundAt: created
            )
        }, bySessionID: releaser, at: released)
        store.clearReleased(worktreeID: "rebound")
        await store.flushPersistence()
        XCTAssertEqual(store.record(worktreeID: "saved")?.releasedAt, released)
        XCTAssertEqual(commits.withLock { $0 }, 0, "A blocked open must not attempt an insert against an unknown revision")
        let blocked = store.continuityStatus
        XCTAssertEqual(blocked.saveState, "failed")
        XCTAssertNotNil(blocked.diagnostic)

        try FileManager.default.removeItem(at: database)
        await store.flushPersistence()
        XCTAssertEqual(store.continuityStatus.saveState, "saved")
        XCTAssertEqual(commits.withLock { $0 }, 4)
        let restored = WorktreeOwnershipStore()
        await restored.bootstrap(fileURL: file, backupsDirectoryURL: nil, databaseURL: database)
        let row = try XCTUnwrap(restored.record(worktreeID: "saved"))
        XCTAssertEqual(row.createdBySessionID, creator)
        XCTAssertEqual(row.releasedBySessionID, releaser)
        XCTAssertEqual(row.releasedAt, released)
        XCTAssertEqual(row.path, "/new/saved")
        let rebound = try XCTUnwrap(restored.record(worktreeID: "rebound"))
        XCTAssertNil(rebound.releasedAt)
        XCTAssertNil(rebound.releasedBySessionID)
        XCTAssertEqual(rebound.delegationScopeID, scope)
        XCTAssertEqual(rebound.path, "/new/rebound")
        XCTAssertNil(restored.record(worktreeID: "untracked"))
        XCTAssertEqual(restored.ownedUnreleasedWorktreeIDs(createdBy: [creator]), ["rebound", "detached"])
    }

    func testWorktreeSaveErrorCanReadOwnershipAndRetryClearsTheDiagnostic() async throws {
        struct CommitFailure: Error, CustomStringConvertible {
            let store: WorktreeOwnershipStore
            var description: String {
                "Unsaved worktrees \(store.records.count)"
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("OwnershipDiagnostic-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let failing = OSAllocatedUnfairLock(initialState: WorktreeOwnershipStore?.none)
        let store = WorktreeOwnershipStore(beforeCommit: {
            if let source = failing.withLock({ $0 }) { throw CommitFailure(store: source) }
        })
        await store.bootstrap(fileURL: directory.appendingPathComponent(WorktreeOwnershipStore.filename), backupsDirectoryURL: nil)
        failing.withLock { $0 = store }
        store.record(WorktreeOwnershipRecord(worktreeID: "w", path: "/w", createdAt: Date()))
        await store.flushPersistence()
        let failed = store.continuityStatus
        failing.withLock { $0 = nil }
        await store.flushPersistence()
        let saved = store.continuityStatus
        XCTAssertEqual(failed.saveState, "failed")
        XCTAssertTrue(try XCTUnwrap(failed.diagnostic).contains("Unsaved worktrees 1"))
        XCTAssertEqual(saved.saveState, "saved")
        XCTAssertNil(saved.diagnostic)
    }

    func testWorktreeOwnershipStorePersistsAndRecoversOffMainActor() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorktreeOwnershipOffMain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent(WorktreeOwnershipStore.filename)
        let creatorID = UUID()
        let releaserID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
        let releasedAt = Date(timeIntervalSince1970: 1_750_000_060)

        let commitOffMainTracker = OSAllocatedUnfairLock(initialState: (commits: 0, allOffMain: true))

        let result = await Task.detached { () -> (WorktreeOwnershipStore.LoadState, String, Set<String>, WorktreeOwnershipRecord?, WorktreeOwnershipRecord?) in
            let store = WorktreeOwnershipStore(beforeCommit: {
                let offMain = !Thread.isMainThread
                commitOffMainTracker.withLock { state in
                    state.commits += 1
                    state.allOffMain = state.allOffMain && offMain
                }
            })
            await store.bootstrap(fileURL: fileURL, backupsDirectoryURL: nil)

            await withTaskGroup(of: Void.self) { group in
                for index in 0 ..< 8 {
                    group.addTask {
                        let worktreeID = "wt-\(index)"
                        store.record(WorktreeOwnershipRecord(
                            worktreeID: worktreeID,
                            path: "/tmp/\(worktreeID)",
                            createdBySessionID: creatorID,
                            createdAt: createdAt.addingTimeInterval(TimeInterval(index))
                        ))
                        _ = store.ownedUnreleasedWorktreeIDs(createdBy: [creatorID])
                    }
                }
            }

            store.markReleased(
                [AgentSessionWorktreeBindingSummary(
                    id: "wt-0",
                    repositoryID: "repo-1",
                    repoKey: "repo-1",
                    logicalRootPath: "/tmp/repo",
                    worktreeID: "wt-0",
                    worktreeRootPath: "/tmp/wt-0",
                    branch: "feature/wt-0",
                    boundAt: createdAt
                )],
                bySessionID: releaserID,
                at: releasedAt
            )
            await store.flushPersistence()

            let reloaded = WorktreeOwnershipStore()
            await reloaded.bootstrap(fileURL: fileURL, backupsDirectoryURL: nil)
            let unreleased = reloaded.ownedUnreleasedWorktreeIDs(createdBy: [creatorID])
            return (
                reloaded.loadState,
                reloaded.continuityStatus.saveState,
                unreleased,
                reloaded.record(worktreeID: "wt-0"),
                reloaded.record(worktreeID: "wt-7")
            )
        }.value

        let commitStats = commitOffMainTracker.withLock { $0 }
        XCTAssertEqual(commitStats.commits, 9)
        XCTAssertTrue(commitStats.allOffMain)
        XCTAssertEqual(result.0, .ready)
        XCTAssertEqual(result.1, "saved")
        XCTAssertEqual(result.2, Set((1 ..< 8).map { "wt-\($0)" }))
        XCTAssertEqual(result.3?.createdBySessionID, creatorID)
        XCTAssertEqual(result.3?.releasedBySessionID, releaserID)
        XCTAssertEqual(result.3?.releasedAt, releasedAt)
        XCTAssertEqual(result.4?.createdBySessionID, creatorID)
        XCTAssertNil(result.4?.releasedAt)
    }
}
