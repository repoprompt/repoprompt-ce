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

    func testOracleRecoveryActionsPrecedeAllBodiesGuidanceAndBuilderSelectionWithoutDuplication() throws {
        let chatID = UUID()
        let locator = OracleLogPage.makeAppStandaloneRowLocator(
            chatID: chatID, rowID: UUID(), role: .assistant, text: "Detailed answer body"
        )
        let action = OracleLogPage.ActionEntry(
            index: .row(0),
            role: .assistant,
            source: .text,
            totalBytes: 20,
            nextActionArguments: [
                "op": .string("read"),
                "chat_id": .string(chatID.uuidString),
                "page": .object(["id": .string(locator.rawValue), "offset": .int(0)])
            ]
        ).toValue()

        // 1. Context Builder: actions precede Final Prompt, Selection, and Plan body
        let builderValue: Value = .object([
            "context_id": .string(UUID().uuidString),
            "status": .string("completed"),
            "prompt": .string("Prompt body text"),
            "file_count": .int(1),
            "selection": .string("Sources/App.swift"),
            "response_type": .string("plan"),
            "plan": .object([
                "chat_id": .string("short-1"),
                "mode": .string("plan"),
                "response": .string("Generated plan body")
            ]),
            "actions": .array([action])
        ])
        let builderBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "context_builder", args: [:], result: builderValue,
            emitResources: false, devinCatalog: { nil }, codexCatalogRecords: { [] }
        )
        guard case let .text(builderFirst, _, _) = try XCTUnwrap(builderBlocks.first) else {
            return XCTFail("Expected text block")
        }
        let builderActionIdx = try XCTUnwrap(builderFirst.range(of: locator.rawValue)?.lowerBound)
        let promptIdx = try XCTUnwrap(builderFirst.range(of: "## Final Prompt")?.lowerBound)
        let selectionIdx = try XCTUnwrap(builderFirst.range(of: "## Selection")?.lowerBound)
        XCTAssertLessThan(builderActionIdx, promptIdx)
        XCTAssertLessThan(promptIdx, selectionIdx)

        // 2. Five-lane ask_oracle group with custom guidance: actions precede custom guidance and all lanes, end marker stays last
        let groupID = UUID()
        let turnID = UUID()
        var laneResults: [Value] = []
        var laneActions: [Value] = []
        for idx in 0 ..< 5 {
            let memberID = UUID()
            let body = "Lane \(idx) answer body"
            let laneLoc = OracleLogPage.makeAppGroupTurnResultLocator(
                groupID: groupID, laneIndex: idx, memberID: memberID, publicChatID: "lane-\(idx)",
                turnID: turnID, source: .response, outcome: "completed", text: body
            )
            laneResults.append(.object([
                "lane_index": .int(idx),
                "role": .string(idx == 0 ? "primary" : "additional"),
                "chat_id": .string("lane-\(idx)"),
                "model_id": .string("model-\(idx)"),
                "status": .string("completed"),
                "response": .string(body)
            ]))
            laneActions.append(OracleLogPage.ActionEntry(
                index: .laneIndex(idx),
                role: .assistant,
                source: .response,
                totalBytes: body.utf8.count,
                nextActionArguments: [
                    "op": .string("read"),
                    "chat_id": .string("lane-\(idx)"),
                    "page": .object(["id": .string(laneLoc.rawValue), "offset": .int(0)])
                ]
            ).toValue())
        }
        let groupValue: Value = .object([
            "oracle_group_id": .string(groupID.uuidString),
            "oracle_count": .int(5),
            "status": .string("completed"),
            "chat_id": .string("lane-0"),
            "mode": .string("review"),
            "response": .string("Lane 0 answer body"),
            "oracle_reconciliation_guidance": .string("Custom reconciliation rule alpha."),
            "oracle_results": .array(laneResults),
            "actions": .array(laneActions)
        ])
        let mdBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "ask_oracle", args: [:], result: groupValue,
            emitResources: false, devinCatalog: { nil }, codexCatalogRecords: { [] }
        )
        guard case let .text(mdText, _, _) = try XCTUnwrap(mdBlocks.first) else {
            return XCTFail("Expected markdown block")
        }
        let actionsHeader = try XCTUnwrap(mdText.range(of: "**Local recovery actions**"))
        let customGuidance = try XCTUnwrap(mdText.range(of: "Custom reconciliation rule alpha."))
        let firstLane = try XCTUnwrap(mdText.range(of: "### Oracle\n"))
        XCTAssertLessThan(actionsHeader.lowerBound, customGuidance.lowerBound)
        XCTAssertLessThan(customGuidance.lowerBound, firstLane.lowerBound)
        XCTAssertTrue(mdText.hasSuffix("\n\nEnd of Oracle group: 5 lanes above.\n"))

        // 3. Generic JSON fallback on oracle_chat_log shows actions once (stripped from presentation copy)
        let liveCollectValue: Value = .object([
            "oracle_group_id": .string(groupID.uuidString),
            "oracle_turn_id": .string(turnID.uuidString),
            "status": .string("running"),
            "lanes": .array([]),
            "actions": .array([action])
        ])
        let collectBlocks = ToolOutputFormatter.buildContentBlocks(
            toolName: "oracle_chat_log", args: ["op": .string("collect")], result: liveCollectValue,
            emitResources: false, devinCatalog: { nil }, codexCatalogRecords: { [] }
        )
        guard case let .text(collectText, _, _) = try XCTUnwrap(collectBlocks.first) else {
            return XCTFail("Expected text block")
        }
        XCTAssertEqual(collectText.components(separatedBy: locator.rawValue).count - 1, 1)

        // 4. Explicit page emits one compact JSON block in both Markdown and _rawJSON modes with next_action before text
        let escapeBody = "  \"quoted\" / \\ \0 ```fence```\r\n  "
        let pageLoc = OracleLogPage.makeAppBackgroundGroupLocator(
            groupID: groupID, laneIndex: 4, memberID: UUID(), publicChatID: "lane-4",
            turnID: turnID, source: .response, outcome: "completed", text: escapeBody
        )
        let pageDict = try OracleLogPage.sliceBody(
            text: escapeBody,
            locator: pageLoc,
            role: .assistant,
            source: .response,
            outcome: "completed",
            offset: 0,
            maxBytes: OracleLogPage.defaultMaxBytes,
            explicitMaxBytes: false,
            baseFields: [
                "oracle_group_id": .string(groupID.uuidString),
                "oracle_turn_id": .string(turnID.uuidString),
                "chat_id": .string("lane-4"),
                "backend": .string("app"),
                "context_id": .string(UUID().uuidString),
                "agent_session_id": .string(UUID().uuidString),
                "agent_run_id": .string(UUID().uuidString),
                "status": .string("completed"),
                "answer_ready": .bool(true),
                "partial": .bool(false)
            ],
            extraPageFields: ["lane_index": .int(4)],
            nextActionBaseArguments: [
                "op": .string("collect"),
                "oracle_group_id": .string(groupID.uuidString),
                "oracle_turn_id": .string(turnID.uuidString)
            ]
        )
        for rawFlag in [false, true] {
            var callArgs: [String: Value] = [
                "op": .string("collect"),
                "page": .object(["id": .string(pageLoc.rawValue), "offset": .int(0)])
            ]
            if rawFlag { callArgs["_rawJSON"] = .bool(true) }
            let blocks = ToolOutputFormatter.buildContentBlocks(
                toolName: "oracle_chat_log", args: callArgs, result: .object(pageDict),
                emitResources: false, devinCatalog: { nil }, codexCatalogRecords: { [] }
            )
            XCTAssertEqual(blocks.count, 1)
            guard case let .text(payload, _, _) = blocks[0] else { return XCTFail("Expected text block") }
            XCTAssertLessThanOrEqual(OracleLogPage.encodedJSONStringByteCount(payload), OracleLogPage.maxEncodedJSONStringBytes)
            let nextRange = try XCTUnwrap(payload.range(of: "\"next_action\":"))
            let textRange = try XCTUnwrap(payload.range(of: "\"text\":"))
            XCTAssertLessThan(nextRange.lowerBound, textRange.lowerBound)
            let decoded = try JSONDecoder().decode(Value.self, from: Data(payload.utf8))
            XCTAssertEqual(decoded.objectValue?["text"]?.stringValue, escapeBody)
        }
    }
}
