import Foundation
import RepoPromptAgentRuntime
import XCTest

final class ProviderCoordinatorTypesTests: XCTestCase {
    func testCodexNativeSlashCommandBehaviorsAndSubtitles() {
        XCTAssertEqual(CodexNativeSlashCommand.compact.behavior, .controlPlane)
        XCTAssertEqual(CodexNativeSlashCommand.goal.behavior, .controlPlane)
        XCTAssertEqual(CodexNativeSlashCommand.computerUse.behavior, .userTurnWrapper)
        XCTAssertEqual(CodexNativeSlashCommand.computerUse.rawValue, "computer-use")
        for command in CodexNativeSlashCommand.allCases {
            XCTAssertFalse(command.subtitle.isEmpty)
        }
    }

    func testCodexGoalSlashActionParsingAndValidation() {
        XCTAssertEqual(CodexGoalSlashPolicy.goalSlashAction(from: "   \n "), .show)
        XCTAssertEqual(CodexGoalSlashPolicy.goalSlashAction(from: "CLEAR"), .clear)
        XCTAssertEqual(CodexGoalSlashPolicy.goalSlashAction(from: " pause "), .pause)
        XCTAssertEqual(CodexGoalSlashPolicy.goalSlashAction(from: "Resume"), .resume)
        XCTAssertEqual(
            CodexGoalSlashPolicy.goalSlashAction(from: "  ship release  "),
            .setObjective("ship release")
        )

        let atLimit = String(repeating: "a", count: CodexGoalSlashPolicy.maxThreadGoalObjectiveCharacters)
        XCTAssertNil(CodexGoalSlashPolicy.goalObjectiveValidationMessage(atLimit))

        let overLimit = String(repeating: "a", count: CodexGoalSlashPolicy.maxThreadGoalObjectiveCharacters + 1)
        let message = CodexGoalSlashPolicy.goalObjectiveValidationMessage(overLimit)
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("4,001") == true)
        XCTAssertTrue(message?.contains("4,000") == true)
        XCTAssertEqual(CodexGoalSlashPolicy.formattedCharacterCount(1_234_567), "1,234,567")
    }

    func testClaudeAndOversightOutcomesPreserveEquatableSemantics() {
        XCTAssertEqual(ClaudeEnsureSessionOutcome.ready, .ready)
        XCTAssertNotEqual(ClaudeEnsureSessionOutcome.failed(message: "a"), .superseded)
        XCTAssertEqual(ClaudeNativeSendOutcome.sent, .sent)
        XCTAssertNotEqual(ClaudeNativeSendOutcome.failed(message: "x"), .superseded)
        XCTAssertEqual(CodexOversightCompactionStart.started, .started)
        XCTAssertNotEqual(CodexOversightCompactionStart.notStarted, .startFailed("boom"))
    }
}
