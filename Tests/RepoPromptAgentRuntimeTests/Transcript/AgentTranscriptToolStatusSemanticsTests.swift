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
}
