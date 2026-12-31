import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentTranscriptToolStatusSemanticsTests: XCTestCase {
    func testBackgroundOracleResultClassificationMatrix() {
        let groupedTurn = UUID()
        let groupID = UUID()
        XCTAssertTrue(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "oracle_turn_id": groupedTurn.uuidString,
            "oracle_group_id": groupID.uuidString
        ]))

        let standaloneTurn = OracleBackgroundContract.makeStandaloneTurnID()
        XCTAssertTrue(OracleBackgroundContract.isStandaloneTurnID(standaloneTurn))
        XCTAssertTrue(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "oracle_turn_id": standaloneTurn.uuidString,
            "chat_id": UUID().uuidString
        ]))

        XCTAssertFalse(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "oracle_turn_id": UUID().uuidString,
            "chat_id": UUID().uuidString
        ]), "ordinary v4 UUIDs are blocking assistant turns, not standalone background turns")
        XCTAssertFalse(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "oracle_turn_id": standaloneTurn.uuidString
        ]), "standalone turns require chat_id")
        XCTAssertFalse(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "oracle_turn_id": groupedTurn.uuidString
        ]), "grouped turns require oracle_group_id")
        XCTAssertFalse(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "oracle_turn_id": standaloneTurn.uuidString,
            "chat_id": "not-a-uuid"
        ]))
    }

    func testCurrentProcessTurnListIsBackgroundOracleResult() {
        XCTAssertTrue(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult([
            "scope": "current_process",
            "turns": []
        ]))
    }

    func testForegroundPagesStayOutOfBackgroundClassificationAndRetentionExcludesBodiesAndManifests() throws {
        let groupID = UUID()
        let turnID = UUID()
        let chatID = UUID()
        let largeBody = String(repeating: "SECRET_BODY_CHUNK_", count: 300)
        let foregroundGroupPage: [String: Any] = [
            "chat_id": "lane-1",
            "oracle_group_id": groupID.uuidString,
            "partial": true,
            "next_action": NSNull(),
            "page": [
                "id": "v1.gt.\(groupID.uuidString).1.\(turnID.uuidString).\(String(repeating: "a", count: 64))",
                "offset": 0,
                "returned_bytes": largeBody.utf8.count,
                "total_bytes": largeBody.utf8.count,
                "role": "assistant",
                "source": "partial_response",
                "outcome": "failed",
                "lane_index": 1,
                "turn_id": turnID.uuidString
            ],
            "text": largeBody
        ]
        XCTAssertFalse(
            AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(foregroundGroupPage),
            "Foreground turn_id inside page must not trigger background classification"
        )

        let discoveryManifest: [String: Any] = [
            "chat_id": chatID.uuidString,
            "next_action": NSNull(),
            "page": [
                "actions": (0 ..< 15).map { row -> [String: Any] in
                    [
                        "row": row,
                        "role": "assistant",
                        "source": "text",
                        "total_bytes": 4096,
                        "next_action": [
                            "tool": "oracle_chat_log",
                            "arguments": [
                                "op": "read",
                                "chat_id": chatID.uuidString,
                                "page": [
                                    "id": "v1.ar.\(UUID().uuidString).\(String(repeating: "b", count: 64))",
                                    "offset": 0
                                ]
                            ]
                        ]
                    ]
                }
            ]
        ]
        XCTAssertFalse(AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(discoveryManifest))

        for payload in [foregroundGroupPage, discoveryManifest] {
            let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
            let item = AgentChatItem(
                kind: .toolResult,
                text: jsonString,
                toolName: "oracle_chat_log",
                toolResultJSON: jsonString,
                toolIsError: false
            )
            let inspection = AgentToolResultPersistencePolicy.inspectRetention(for: item)
            let persistedBytes = try XCTUnwrap(inspection.persistedPayloadByteCount)
            XCTAssertLessThanOrEqual(persistedBytes, AgentToolResultPersistencePolicy.maxPersistedToolSummaryBytes)
            let sanitized = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: item))
            let persistedJSON = try XCTUnwrap(sanitized.resultJSON)
            XCTAssertFalse(persistedJSON.contains("SECRET_BODY_CHUNK_"))
            XCTAssertFalse(persistedJSON.contains("v1.ar."))
            XCTAssertFalse(persistedJSON.contains("v1.gt."))
        }
    }
}
