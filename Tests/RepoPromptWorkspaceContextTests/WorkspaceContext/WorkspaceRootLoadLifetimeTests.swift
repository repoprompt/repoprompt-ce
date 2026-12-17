@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceRootLoadLifetimeTests: XCTestCase {
    func testReloadDoesNotJoinAnUnloadedRootOrLoseItsOwnFlightToLateCleanup() async throws {
        let path = try makeTestDirectory().path
        let store = WorkspaceFileContextStore()
        let (tasks, launched) = AsyncStream<Task<Void, Never>>.makeStream()
        var cleanup = tasks.makeAsyncIterator()
        await store.setRootLoadCleanupTaskDidLaunchHandlerForTesting { launched.yield($0) }
        let first = Gate()
        let second = Gate()
        defer {
            first.open()
            second.open()
            launched.finish()
        }
        await store.setRootLoadSettlementHandlerForTesting { _, phase in
            if phase == .flightCleanup { await first.hold() }
        }
        let original = try await store.loadRoot(path: path)
        guard await XCTWaiter.fulfillment(of: [first.entered], timeout: 10) == .completed else {
            return XCTFail("Timed out waiting for initial cleanup")
        }
        await store.unloadRoot(id: original.id)

        await store.setRootLoadSettlementHandlerForTesting { _, phase in
            if phase == .flightCleanup { await second.hold() }
        }
        let replacement = try await store.loadRoot(path: path)
        XCTAssertNotEqual(replacement.id, original.id)
        guard await XCTWaiter.fulfillment(of: [second.entered], timeout: 10) == .completed else {
            return XCTFail("Timed out waiting for replacement cleanup")
        }
        launched.finish()
        let firstCleanup = await cleanup.next()
        let secondCleanup = await cleanup.next()
        first.open()
        try await XCTUnwrap(firstCleanup).value

        // Late cleanup of the first load must leave the second load and its settings intact.
        do {
            _ = try await store.loadRoot(path: path, skipSymlinks: false)
            XCTFail("A conflicting request joined the replacement load")
        } catch WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentConfiguration {}
        let joined = try await store.loadRoot(path: path)
        XCTAssertEqual(joined.id, replacement.id)
        second.open()
        try await XCTUnwrap(secondCleanup).value
        let roots = await store.rootRefs()
        XCTAssertEqual(roots.map(\.id), [replacement.id])
        await store.unloadRoot(id: replacement.id)
    }

    func testDeliveryCannotReturnADeadRootAfterExplicitUnload() async throws {
        for owning in [false, true] {
            let path = try makeTestDirectory().path
            let store = WorkspaceFileContextStore()
            let delivery = Gate()
            defer { delivery.open() }
            if owning {
                await store.setRootLoadWillReturnHandlerForTesting { _, _ in await delivery.hold() }
            } else {
                await store.setRootLoadSettlementHandlerForTesting { _, phase in
                    if phase == .sharedDelivery { await delivery.hold() }
                }
            }
            let pending = Task {
                try await store.loadRoot(path: path, cancelUnderlyingLoadOnCallerCancellation: owning)
            }
            guard await XCTWaiter.fulfillment(of: [delivery.entered], timeout: 10) == .completed else {
                return XCTFail("Timed out waiting for root delivery")
            }
            let roots = await store.rootRefs()
            let id = try XCTUnwrap(roots.first?.id)
            await store.unloadRoot(id: id)
            await store.setRootLoadWillReturnHandlerForTesting(nil)
            await store.setRootLoadSettlementHandlerForTesting(nil)
            let replacement = try await store.loadRoot(path: path)
            delivery.open()
            do {
                _ = try await pending.value
                XCTFail("Returned an explicitly unloaded root to an owning=\(owning) caller")
            } catch let WorkspaceFileContextStoreError.rootNotLoaded(staleID) {
                XCTAssertEqual(staleID, id)
            }
            let remaining = await store.rootRefs()
            XCTAssertEqual(remaining.map(\.id), [replacement.id])
            await store.unloadRoot(id: replacement.id)
        }
    }

    private struct Gate {
        let entered = XCTestExpectation(description: "Reached root load suspension")
        private let barrier = AsyncStream<Void>.makeStream()

        func hold() async {
            entered.fulfill()
            var iterator = barrier.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        func open() {
            barrier.continuation.finish()
        }
    }
}
