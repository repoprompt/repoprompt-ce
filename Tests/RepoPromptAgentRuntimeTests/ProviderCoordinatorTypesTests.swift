import Foundation
import RepoPromptAgentRuntime
import XCTest

final class ProviderCoordinatorTypesTests: XCTestCase {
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
}
