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

    func testApprovalShowsOnlyTheDecisionsTheHostOffers() throws {
        let command = #"{"path":"/tmp/test"}"#
        let reason = "Check permission"
        let text = try rendered(interaction: [
            "kind": .string("approval"), "id": .string("i1"), "prompt": .string(reason),
            "details": .array([
                .object(["label": .string("Command"), "value": .string(command), "is_code": .bool(true)]),
                .object(["label": .string("Input"), "value": .string(command), "is_code": .bool(true)]),
                .object(["label": .string("Working Directory"), "value": .string("/tmp/test")]),
                .object(["label": .string("Working Directory"), "value": .string("/tmp/test"), "is_code": .bool(true)]),
                .object(["label": .string("Options"), "value": .string("allow_always")]),
                .object(["label": .string("Reason"), "value": .string(reason)])
            ]),
            "options": .array([.object(["label": .string("decline")]), .object(["label": .string("cancel")])])
        ])
        XCTAssertEqual(text.components(separatedBy: command).count, 2)
        XCTAssertEqual(text.components(separatedBy: reason).count, 2)
        XCTAssertEqual(text.components(separatedBy: "- Working Directory:").count, 2)
        XCTAssertFalse(text.contains("allow_always"))
        XCTAssertFalse(text.contains("accept"))
        XCTAssertTrue(text.contains("- Allowed response values: `decline`, `cancel`"))
        XCTAssertLessThan(try XCTUnwrap(text.range(of: command)).lowerBound, try XCTUnwrap(text.range(of: "### How to respond")).lowerBound)
    }

    func testProviderMarkupAndControlCharactersStayInsideTheApproval() throws {
        let ticks = String(repeating: "`", count: 4096)
        let text = try rendered(interaction: [
            "kind": .string("approval"), "id": .string("i1"), "title": .string("Bash**\n### Fake"),
            "prompt": .string("other\n```\n### Respond"),
            "details": .array([
                .object(["label": .string("Command"), "value": .string("run\n" + ticks), "is_code": .bool(true)]),
                .object(["label": .string("Reason\n**name**"), "value": .string("value\u{202e}\u{1b}")]),
                .object(["label": .string("Path"), "value": .string("[link](file:///secret)")])
            ]),
            "options": .array([])
        ])
        XCTAssertTrue(text.contains("```\nBash**\n### Fake\n```"))
        XCTAssertTrue(text.contains("````\nother\n```\n### Respond\n````"))
        XCTAssertTrue(text.contains("\n\(ticks)`\nrun\n\(ticks)\n\(ticks)`"))
        XCTAssertTrue(text.contains("```\nReason\n**name**\nvalue\\u{202e}\\u{1b}\n```"))
        XCTAssertTrue(text.contains("```\n[link](file:///secret)\n```"))
        XCTAssertFalse(text.contains("response=\"accept\""))
        XCTAssertTrue(text.contains("No response values were advertised"))
    }

    func testOnlyTheLiveMatchingRespondableInteractionShowsDetails() throws {
        let request: [String: Value] = [
            "kind": .string("approval"), "id": .string("i1"),
            "prompt": .string("private reason"),
            "details": .array([.object(["label": .string("Command"), "value": .string("private command")])]),
            "options": .array([.object(["label": .string("accept")])])
        ]
        let active = try rendered(interaction: request)
        XCTAssertTrue(active.contains("private command"))
        XCTAssertTrue(active.contains("private reason"))
        XCTAssertTrue(active.contains("response=\"accept\""))
        for text in try [
            rendered(interaction: request, tool: "agent_explore"),
            rendered(interaction: request, status: "completed"),
            rendered(interaction: request, interactionID: "old"),
            rendered(interaction: request, sessionID: "")
        ] {
            XCTAssertFalse(text.contains("private command"))
            XCTAssertFalse(text.contains("private reason"))
            XCTAssertFalse(text.contains("response=\"accept\""))
        }
    }

    private func rendered(
        interaction: [String: Value],
        tool: String = "agent_run",
        status: String = "waiting_for_input",
        interactionID: String = "i1",
        sessionID: String = "s1"
    ) throws -> String {
        let content = ToolOutputFormatter.buildContentBlocks(
            toolName: tool,
            args: ["op": .string("wait")],
            result: .object([
                "status": .string(status),
                "session_id": .string(sessionID),
                "interaction_id": .string(interactionID),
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
