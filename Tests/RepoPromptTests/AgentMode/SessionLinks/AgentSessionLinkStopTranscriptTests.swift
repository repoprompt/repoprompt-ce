import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkStopTranscriptTests: XCTestCase {
    func testTimedOutAndDuplicateStopReceiptsExposeOnlyDecisionFields() throws {
        let targetID = UUID()
        let timedOut = DomainAgentSessionLinkStopReceipt(
            requestID: UUID(), targetSessionID: targetID,
            result: .stopFailed, failureReason: .teardownTimeout,
            stopRequested: true, teardownCompleted: false,
            targetItemID: UUID().uuidString, auditStatus: .unknown,
            resultingRunState: "cancelled", settledAt: Date()
        )
        let value = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(timedOut), targetSessionID: targetID
        )
        guard case let .object(payload) = value else { return XCTFail("expected object") }
        XCTAssertEqual(Set(payload.keys), ["result", "session_id", "reason", "warning"])
        XCTAssertEqual(payload["result"]?.stringValue, "stop_failed")
        XCTAssertEqual(payload["reason"]?.stringValue, "teardown_timeout")
        XCTAssertNotNil(payload["warning"]?.stringValue)
        let replay = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(timedOut.markedDuplicate()), targetSessionID: targetID
        )
        let replayPayload = try XCTUnwrap(replay.objectValue)
        XCTAssertEqual(replayPayload["result"], payload["result"])
        XCTAssertEqual(replayPayload["reason"], payload["reason"])
        XCTAssertEqual(replayPayload["warning"], payload["warning"])
        XCTAssertEqual(replayPayload["duplicate"], .bool(true))
        let idle = DomainAgentSessionLinkStopReceipt(
            requestID: UUID(), targetSessionID: targetID,
            result: .notRunning, stopRequested: false,
            auditStatus: .notRequired, settledAt: Date()
        )
        let idleValue = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(idle), targetSessionID: targetID
        )
        let idlePayload = try XCTUnwrap(idleValue.objectValue)
        XCTAssertEqual(Set(idlePayload.keys), ["result", "session_id"])
        let failed = DomainAgentSessionLinkStopReceipt(
            requestID: UUID(), targetSessionID: targetID,
            result: .stopFailed, failureReason: .terminalPublicationRejected,
            stopRequested: true, auditStatus: .notRequired, settledAt: Date()
        )
        let failedValue = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(failed), targetSessionID: targetID
        )
        let failedPayload = try XCTUnwrap(failedValue.objectValue)
        XCTAssertEqual(failedPayload["result"]?.stringValue, "stop_failed")
        XCTAssertEqual(failedPayload["reason"]?.stringValue, "terminal_publication_rejected")
    }

    func testFlatReceiptContainsNoAuditOrRequestIdentity() throws {
        let targetID = UUID()
        let receipt = DomainAgentSessionLinkStopReceipt(
            requestID: UUID(), targetSessionID: targetID,
            result: .stopped, stopRequested: true, teardownCompleted: true,
            targetItemID: UUID().uuidString, auditStatus: .persisted,
            resultingRunState: "cancelled", settledAt: Date()
        )
        let rendered = try AgentSessionLinkMCPToolService.stopOutcomeValue(
            .receipt(receipt), targetSessionID: targetID
        )
        guard case let .object(payload) = rendered else { return XCTFail("expected object") }
        XCTAssertEqual(Set(payload.keys), ["result", "session_id"])
        XCTAssertEqual(payload["result"]?.stringValue, "stopped")
        XCTAssertEqual(payload["session_id"]?.stringValue, targetID.uuidString)
    }
}
