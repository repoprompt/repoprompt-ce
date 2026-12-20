import Foundation
import MCP
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLaneMCPToolServiceTests: XCTestCase {
    func testCreationReceiptIsFlatAndAllocationRefusalHasNoSessionID() {
        let sessionID = UUID()
        let workspaceID = UUID()
        var receipt = AgentSessionLaneCreateReceipt(
            result: .created,
            sessionID: sessionID,
            sessionName: "Review",
            linked: true,
            reason: nil,
            firstTask: .delivered,
            laneCount: 3,
            duplicate: true,
            workspaceName: "Café \"QA\"",
            targetWorkspaceID: workspaceID
        )
        let payload = AgentSessionLaneMCPToolService.render(receipt).objectValue
        XCTAssertEqual(payload?["result"]?.stringValue, "created")
        XCTAssertEqual(payload?["session_id"]?.stringValue, sessionID.uuidString)
        XCTAssertEqual(payload?["first_task"]?.stringValue, "delivered")
        XCTAssertEqual(payload?["lanes"]?.stringValue, "3/\(AgentSessionLanePolicy.agentSessionLaneMaximumCount)")
        XCTAssertEqual(payload?["duplicate"], .bool(true))
        XCTAssertNil(payload?["link_reason"])
        XCTAssertEqual(payload?["workspace"]?.stringValue, "Café \"QA\"")
        XCTAssertEqual(payload?["deep_link"], .string("repoprompt-ce://agent/session?workspace_id=\(workspaceID)&session_id=\(sessionID)"))
        receipt.targetWorkspaceID = nil
        XCTAssertNil(AgentSessionLaneMCPToolService.render(receipt).objectValue?["deep_link"])

        let refused = AgentSessionLaneMCPToolService.render(
            AgentSessionLaneCreateReceipt.refused(.laneLimitReached, laneCount: AgentSessionLanePolicy.agentSessionLaneMaximumCount)
        ).objectValue
        XCTAssertEqual(refused?["result"]?.stringValue, "lane_limit_reached")
        XCTAssertEqual(refused?["lanes"]?.stringValue, "\(AgentSessionLanePolicy.agentSessionLaneMaximumCount)/\(AgentSessionLanePolicy.agentSessionLaneMaximumCount)")
        XCTAssertNil(refused?["session_id"])
        for reason in [AgentSessionLaneCreateReceipt.Reason.denied, .modelUnavailable, .laneLimitReached] {
            var receipt = AgentSessionLaneCreateReceipt.refused(reason, laneCount: AgentSessionLanePolicy.agentSessionLaneMaximumCount)
            receipt.workspaceName = "Must not leak"
            receipt.targetWorkspaceID = workspaceID
            XCTAssertNil(AgentSessionLaneMCPToolService.render(receipt).objectValue?["workspace"])
            XCTAssertNil(AgentSessionLaneMCPToolService.render(receipt).objectValue?["deep_link"])
        }
    }

    func testWaivedQuotaReceiptOmitsDenominator() {
        var receipt = AgentSessionLaneCreateReceipt(
            result: .created,
            sessionID: UUID(),
            sessionName: nil,
            linked: true,
            reason: nil,
            firstTask: .none,
            laneCount: 3
        )
        receipt.laneQuotaWaived = true
        XCTAssertEqual(AgentSessionLaneMCPToolService.render(receipt).objectValue?["lanes"]?.stringValue, "3")

        receipt.laneQuotaWaived = false
        XCTAssertEqual(
            AgentSessionLaneMCPToolService.render(receipt).objectValue?["lanes"]?.stringValue,
            "3/\(AgentSessionLanePolicy.agentSessionLaneMaximumCount)"
        )

        let refused = AgentSessionLaneCreateReceipt.refused(
            .laneLimitReached,
            laneCount: AgentSessionLanePolicy.agentSessionLaneMaximumCount
        )
        XCTAssertEqual(
            AgentSessionLaneMCPToolService.render(refused).objectValue?["lanes"]?.stringValue,
            "\(AgentSessionLanePolicy.agentSessionLaneMaximumCount)/\(AgentSessionLanePolicy.agentSessionLaneMaximumCount)"
        )
    }

    func testRetirementReceiptsRemainNonDestructiveAndExplainPartialOutcome() {
        let sessionID = UUID()
        let partial = AgentSessionLaneMCPToolService.render(
            .unlinkedNotStashed(sessionID: sessionID)
        ).objectValue
        XCTAssertEqual(partial?["result"]?.stringValue, "unlinked_not_stashed")
        XCTAssertEqual(partial?["session_id"]?.stringValue, sessionID.uuidString)
        let denied = AgentSessionLaneMCPToolService.render(
            .notRetired(sessionID: sessionID, reason: .laneInUse)
        ).objectValue
        XCTAssertEqual(denied?["reason"]?.stringValue, "lane_in_use")
    }

    func testPromptInventoryCarriesCreatedByYouWithoutChangingGrantCapabilities() {
        let observerID = UUID()
        let targetID = UUID()
        let workspaceID = UUID()
        let inventory = DomainAgentSessionLinkInventory(
            sessionID: observerID,
            linkSetRevision: 1,
            authorityRevision: 1,
            items: [DomainAgentSessionLinkInventoryItem(
                linkID: UUID(),
                generation: 1,
                observerSessionID: observerID,
                targetSessionID: targetID,
                displayName: "Lane",
                capabilities: DomainAgentSessionLinkCapability.version1,
                createdAt: Date(timeIntervalSince1970: 0),
                targetWorkspaceID: workspaceID
            )]
        )
        let annotated = AgentSessionLinkPromptInventory(inventory) { $0 == targetID }
        XCTAssertEqual(annotated.items.first?.createdByYou, true)
        XCTAssertEqual(annotated.items.first?.targetWorkspaceID, workspaceID)
        XCTAssertEqual(annotated.items.first?.capabilityNames, inventory.items.first?.capabilityNames)
        XCTAssertEqual(AgentSessionLinkPromptInventory(inventory).items.first?.createdByYou, false)
    }
}
