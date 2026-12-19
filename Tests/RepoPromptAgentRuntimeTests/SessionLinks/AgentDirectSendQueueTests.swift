import RepoPromptAgentRuntime
import XCTest

final class AgentDirectSendQueueTests: XCTestCase {
    func testOnlyWaitingDirectSendBlocksIdleAdmissionAndCanBeStopped() {
        var snapshot = AgentSessionLinkDeliveryReadiness.Snapshot.ready
        XCTAssertTrue(AgentSessionLinkDeliveryReadiness.evaluate(snapshot: snapshot).isReady)
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .notRunning)
        snapshot.hasDirectFollowUps = true
        XCTAssertFalse(AgentSessionLinkDeliveryReadiness.evaluate(snapshot: snapshot).isReady)
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .pendingStart)
        snapshot.stopInProgress = true
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .blocked(.targetBusy))
    }
}
