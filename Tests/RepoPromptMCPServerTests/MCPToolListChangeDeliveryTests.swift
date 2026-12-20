import Foundation
@testable import RepoPromptMCPServer
import XCTest

final class MCPToolListChangeDeliveryTests: XCTestCase {
    func testBroadcastUsesAuthoritativeWindowAndIncludesUnknownOrConflictingRoutes() {
        let run = UUID()
        var scope = MCPToolListBroadcastScope(affectedWindowIDs: [2])
        XCTAssertTrue(scope.includesRun(run, policy: nil, routed: nil, observed: nil))
        XCTAssertTrue(scope.includesConnection(explicit: nil, resolved: nil))
        XCTAssertTrue(scope.includesConnection(explicit: 1, resolved: 3))
        XCTAssertFalse(scope.includesConnection(explicit: 1, resolved: 1))
        scope.recordConnection(runID: run, explicit: 1, resolved: nil)
        XCTAssertFalse(scope.includesRun(run, policy: nil, routed: nil, observed: 1))
        XCTAssertTrue(scope.includesRun(run, policy: nil, routed: nil, observed: 3))
        scope.recordConnection(runID: run, explicit: nil, resolved: nil)
        XCTAssertTrue(scope.includesRun(run, policy: nil, routed: nil, observed: 1))
        XCTAssertTrue(scope.includesRun(run, policy: 1, routed: 3, observed: 1))
        XCTAssertTrue(scope.includesRun(run, policy: 2, routed: 2, observed: 1))
        XCTAssertFalse(scope.includesRun(run, policy: 1, routed: 1, observed: 2))
    }

    func testRetiringOldSocketLeavesSuccessorAndForcedRelistsIntact() {
        var queue = MCPToolListChangedDeliveryQueue()
        defer { queue.cancelAll() }
        let id = UUID()
        let original = MCPRunCatalogSocketIncarnation(
            connectionID: id, connectionIdentity: ObjectIdentifier(self), lifecycleGeneration: 1
        )
        let successor = MCPRunCatalogSocketIncarnation(
            connectionID: id, connectionIdentity: ObjectIdentifier(self), lifecycleGeneration: 2
        )
        var drains = 0
        func startDrain() -> Task<Void, Never> {
            drains += 1
            return Task {}
        }
        queue.enqueue(for: original, force: false, completion: nil, startDrain: startDrain)
        XCTAssertTrue(queue.beginSend(for: original))
        for forced in [false, false, true, true] {
            queue.enqueue(for: successor, force: forced, completion: nil, startDrain: startDrain)
        }
        XCTAssertEqual(drains, 2)
        queue.remove(for: original)
        XCTAssertFalse(queue.finishSend(for: original))
        for more in [true, true, false] {
            XCTAssertTrue(queue.beginSend(for: successor))
            XCTAssertEqual(queue.finishSend(for: successor), more)
        }
        XCTAssertFalse(queue.beginSend(for: successor))
    }
}
