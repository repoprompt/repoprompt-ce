import MCP
import RepoPromptMCPToolOutput
import XCTest

final class ToolOutputFormatterAgentRunApprovalTests: XCTestCase {
    func testApprovalShowsTheCommandBeingApproved() throws {
        let command = "gh api repos/o/r --jq '```'\nrm -rf build"
        let text = try rendered(interaction: [
            "id": .string("i1"),
            "kind": .string("approval"),
            "title": .string("Bash"),
            "details": .array([
                .object(["label": .string("Command"), "value": .string(command), "is_code": .bool(true)]),
                .object(["label": .string("Command"), "value": .string(command), "is_code": .bool(true)]),
                .object(["label": .string("Reason"), "value": .string("Not on the allow list"), "is_code": .bool(false)])
            ])
        ])

        XCTAssertTrue(text.contains("**Approval request: Bash**"))
        XCTAssertTrue(text.contains("- Command:\n````\n\(command)\n````"))
        XCTAssertTrue(text.contains("- Reason: Not on the allow list"))
        XCTAssertEqual(text.components(separatedBy: "- Command:").count, 2)
    }

    func testOnlyApprovalsRenderDetails() throws {
        let text = try rendered(interaction: [
            "id": .string("i1"),
            "kind": .string("question"),
            "details": .array([.object(["label": .string("Internal"), "value": .string("hidden")])])
        ])

        XCTAssertFalse(text.contains("Approval request"))
        XCTAssertFalse(text.contains("hidden"))
    }

    private func rendered(interaction: [String: Value]) throws -> String {
        let content = ToolOutputFormatter.buildContentBlocks(
            toolName: "agent_run",
            args: ["op": .string("wait")],
            result: .object([
                "status": .string("waiting_for_input"),
                "session_id": .string("s1"),
                "interaction_id": .string("i1"),
                "interaction": .object(interaction)
            ]),
            emitResources: false,
            devinCatalog: { nil },
            codexCatalogRecords: { [] }
        )
        guard case let .text(text, _, _) = content.first else {
            XCTFail("Expected text content")
            return ""
        }
        return text
    }
}
