import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkLaneTransactionsTests: XCTestCase {
    func testCreateRequestCanonicalSelectorAndDeterministicDigest() {
        let workspaceID = UUID()
        XCTAssertEqual(AgentSessionLaneCreateRequest.canonicalSelector(nil), "caller-workspace")
        XCTAssertEqual(
            AgentSessionLaneCreateRequest.canonicalSelector(workspaceID.uuidString.lowercased()),
            "id:\(workspaceID.uuidString)"
        )
        XCTAssertEqual(
            AgentSessionLaneCreateRequest.canonicalSelector("MyRepo"),
            AgentSessionLaneCreateRequest.canonicalSelector("myrepo")
        )

        let requestA = AgentSessionLaneCreateRequest(
            idempotencyKey: "key-1",
            role: "worker",
            modelID: nil,
            sessionName: "Lane A",
            workspaceSelector: "MyRepo",
            message: "Start task",
            workflowReference: nil
        )
        let requestB = AgentSessionLaneCreateRequest(
            idempotencyKey: "key-2",
            role: "worker",
            modelID: nil,
            sessionName: "Lane A",
            workspaceSelector: "myrepo",
            message: "Start task",
            workflowReference: nil
        )
        let requestC = AgentSessionLaneCreateRequest(
            idempotencyKey: "key-1",
            role: "worker",
            modelID: "claude-sonnet",
            sessionName: "Lane A",
            workspaceSelector: "myrepo",
            message: "Start task",
            workflowReference: nil
        )
        XCTAssertEqual(requestA.digest, requestB.digest)
        XCTAssertNotEqual(requestA.digest, requestC.digest)
    }

    func testRetireOutcomeReasonMapsWireReasonAndSubreason() {
        XCTAssertEqual(AgentSessionLaneRetireOutcome.Reason.laneInUseBindings.wireReason, "lane_in_use")
        XCTAssertEqual(AgentSessionLaneRetireOutcome.Reason.laneInUseBindings.subreason, "bindings")
        XCTAssertEqual(AgentSessionLaneRetireOutcome.Reason.laneInUse.wireReason, "lane_in_use")
        XCTAssertEqual(AgentSessionLaneRetireOutcome.Reason.laneInUse.subreason, "unknown")
        XCTAssertEqual(AgentSessionLaneRetireOutcome.Reason.laneBusy.wireReason, "lane_busy")
        XCTAssertNil(AgentSessionLaneRetireOutcome.Reason.laneBusy.subreason)
    }

    func testSpawnAdmissionFailureExtractsStructuredSubreasonOrFallsBack() {
        let withSubreason = AgentSessionLaneSpawnAdmissionFailure(
            detail: #"Refused: {"subreason":"workspace_not_authorized","code":"denied"}"#
        )
        XCTAssertEqual(withSubreason.subreason, "workspace_not_authorized")

        let withCodeOnly = AgentSessionLaneSpawnAdmissionFailure(
            detail: #"Refused: {"code":"quota_exceeded"}"#
        )
        XCTAssertEqual(withCodeOnly.subreason, "quota_exceeded")

        let unstructured = AgentSessionLaneSpawnAdmissionFailure(detail: "plain failure")
        XCTAssertEqual(unstructured.subreason, "scope_denied")
    }

    func testModelRefusalDiagnosticRecordsStageAndReasonCode() {
        var emitted: [String] = []
        AgentSessionLaneModelRefusalDiagnostic.record(
            stage: .preAllocationRevalidation,
            reason: .selectionChanged,
            emit: { emitted.append($0) }
        )
        XCTAssertEqual(
            emitted,
            ["Lane model refused stage=pre_allocation_revalidation reason=model_selection_changed"]
        )
    }
}
