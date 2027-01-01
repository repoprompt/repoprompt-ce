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

    func testRunningToolResultStatusWordFastPathParity() {
        XCTAssertNil(AgentTranscriptIO.runningToolResultStatusWord(from: nil))
        XCTAssertNil(AgentTranscriptIO.runningToolResultStatusWord(from: "{}"))
        XCTAssertNil(AgentTranscriptIO.runningToolResultStatusWord(from: #"{"status":"completed","output":"done"}"#))
        XCTAssertNil(AgentTranscriptIO.runningToolResultStatusWord(from: #"{"content":"running tests succeeded without a status key"}"#))
        XCTAssertEqual(
            AgentTranscriptIO.runningToolResultStatusWord(from: #"{"status":"running","process_id":12}"#),
            "running"
        )
        XCTAssertEqual(
            AgentTranscriptIO.runningToolResultStatusWord(from: #"{"status":"IN_PROGRESS"}"#),
            "in_progress"
        )
        XCTAssertEqual(
            AgentTranscriptIO.runningToolResultStatusWord(from: #"{"status":" Pending "}"#),
            "pending"
        )
        XCTAssertEqual(
            AgentTranscriptIO.runningToolResultStatusWord(from: #"{"status":"\u0072unning"}"#),
            "running"
        )
        XCTAssertNil(
            AgentTranscriptIO.runningToolResultStatusWord(from: #"{"status":"running","scope":"current_process","turns":[]}"#),
            "background oracle results must remain non-running"
        )
    }
}
