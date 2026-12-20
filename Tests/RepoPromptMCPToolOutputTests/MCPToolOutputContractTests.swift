import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptMCPToolOutput
import XCTest

final class MCPToolOutputContractTests: XCTestCase {
    func testUnrelatedToolResultsDoNotLoadModelCatalogs() {
        let result: Value = .object(["text": .string("ok")])
        let cases: [(String, [String: Value])] = [
            ("read_file", [:]),
            ("agent_manage", ["op": .string("list_agents"), "_rawJSON": .bool(true)])
        ]
        for (tool, args) in cases {
            let blocks = ToolOutputFormatter.buildContentBlocks(
                toolName: tool, args: args, result: result, emitResources: false,
                devinCatalog: {
                    XCTFail("Unexpected Devin catalog lookup")
                    return nil
                },
                codexCatalogRecords: {
                    XCTFail("Unexpected Codex catalog lookup")
                    return []
                }
            )
            XCTAssertFalse(blocks.isEmpty)
        }
    }

    func testSessionAdminInventoryFormatterRendersBoundedSummaryAndJSON() {
        let payload: Value = .object([
            "result": .string("ok"),
            "total": .int(12),
            "total_complete": .bool(false),
            "history_complete": .bool(true),
            "endpoints_complete": .bool(false),
            "truncated": .bool(true),
            "sessions": .array([.object(["id": .string("s1")])])
        ])
        let content = SessionAdminToolOutputFormatter.format(
            args: ["op": .string("inventory")],
            value: payload
        )
        XCTAssertEqual(content.count, 1)
        guard case let .text(text, _, _) = content[0] else {
            return XCTFail("Expected text content")
        }
        XCTAssertTrue(text.contains("Session inventory: 12 matching session identities (lower bound; completeness unproven); 1 rows returned."))
        XCTAssertTrue(text.contains("Endpoint/link/orphan coverage is incomplete"))
        XCTAssertTrue(text.contains("The row limit omitted matches"))
        XCTAssertTrue(text.contains("```json"))
    }

    func testOracleLaneMarkdownFormatterOrdersByLaneIndex() {
        let payload = OracleLaneMarkdownPayload(lanes: [
            .init(
                laneIndex: 1,
                chatID: "chat-2",
                providerID: nil,
                modelID: "model-b",
                effectiveReasoningEffort: "high",
                status: .failed,
                response: nil,
                partialResponse: "partial",
                errorCode: "timeout",
                errorMessage: "timed out"
            ),
            .init(
                laneIndex: 0,
                chatID: "chat-1",
                providerID: "openai",
                modelID: "model-a",
                effectiveReasoningEffort: nil,
                status: .completed,
                response: "Primary answer",
                partialResponse: nil,
                errorCode: nil,
                errorMessage: nil
            )
        ])

        let markdown = OracleLaneMarkdownFormatter.format(payload)
        let firstIdx = markdown.range(of: "chat-1")?.lowerBound
        let secondIdx = markdown.range(of: "chat-2")?.lowerBound
        XCTAssertNotNil(firstIdx)
        XCTAssertNotNil(secondIdx)
        if let firstIdx, let secondIdx {
            XCTAssertLessThan(firstIdx, secondIdx)
        }
        XCTAssertTrue(markdown.contains("Primary answer"))
        XCTAssertTrue(markdown.contains("Error [timeout]: timed out"))
        XCTAssertTrue(markdown.contains(OracleLaneMarkdownFormatter.unspecifiedMetadata))
    }

    func testAgentOracleExportInstructionAndMarkdown() {
        let instruction = AgentOracleExport.instruction(path: "oracle \"plan\".md")
        XCTAssertTrue(instruction.contains(#"{"path": "oracle \"plan\".md"}"#), instruction)

        let markdown = AgentOracleExport.oracleMarkdown(request: OracleExportRequest(
            sourceTool: "ask_oracle",
            mode: "review",
            message: "Review PR",
            chatID: "c1",
            response: "Looks solid"
        ))
        XCTAssertEqual(markdown, "# Oracle Review\n\nLooks solid")
    }

    func testRespondRejectsMalformedWaitControlsBeforeDispatch() {
        XCTAssertThrowsError(try AgentRunPostActionWaitOptions.response(
            ["wait": .bool(false), "timeout_seconds": .int(-1)], defaultWaitSeconds: 120
        ))
        XCTAssertThrowsError(try AgentRunPostActionWaitOptions.response(
            ["wait": .string("later")], defaultWaitSeconds: 120
        ))
    }

    func testPostActionWaitOptionsParsingForRespond() throws {
        let defaultNoWait = try AgentRunPostActionWaitOptions.response(
            [:],
            defaultWaitSeconds: 120
        )
        XCTAssertFalse(defaultNoWait.shouldWait)
        XCTAssertNil(defaultNoWait.timeoutSeconds)
        XCTAssertNil(defaultNoWait.ignoredTimeoutWarning)

        let implicitWait = try AgentRunPostActionWaitOptions.response(
            ["timeout_seconds": .int(45)],
            defaultWaitSeconds: 120
        )
        XCTAssertTrue(implicitWait.shouldWait)
        XCTAssertEqual(implicitWait.timeoutSeconds, 45)
        XCTAssertNil(implicitWait.ignoredTimeoutWarning)

        let explicitWaitDefaultTimeout = try AgentRunPostActionWaitOptions.response(
            ["wait": .bool(true)],
            defaultWaitSeconds: 300
        )
        XCTAssertTrue(explicitWaitDefaultTimeout.shouldWait)
        XCTAssertEqual(explicitWaitDefaultTimeout.timeoutSeconds, 300)
        XCTAssertNil(explicitWaitDefaultTimeout.ignoredTimeoutWarning)

        let waitFalseWithTimeout = try AgentRunPostActionWaitOptions.response(
            ["wait": .bool(false), "timeout_seconds": .int(30)],
            defaultWaitSeconds: 120
        )
        XCTAssertFalse(waitFalseWithTimeout.shouldWait)
        XCTAssertNil(waitFalseWithTimeout.timeoutSeconds)
        XCTAssertEqual(
            waitFalseWithTimeout.ignoredTimeoutWarning,
            "Ignoring timeout_seconds because wait=false; the response was accepted without waiting."
        )

        XCTAssertThrowsError(try AgentRunPostActionWaitOptions.response(
            ["wait": .bool(true), "timeout_seconds": .int(-1)],
            defaultWaitSeconds: 120
        ))
    }
}
