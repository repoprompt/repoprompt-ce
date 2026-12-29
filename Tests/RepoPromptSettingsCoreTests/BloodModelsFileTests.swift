import Foundation
@testable import RepoPromptSettingsCore
import XCTest

final class BloodModelsFileTests: XCTestCase {
    func testMapsOracleContextBuilderAndRoles() throws {
        let json = """
        {
          "oracle": { "primary": "devin:gemini-4-neon-high", "additional": ["custom/my-model", "claudeCode:claude-opus-5-6:high"] },
          "context_builder": "claudeCode:claude-sonnet-5-6:low",
          "roles": { "pair": "fxBlood:claude-opus-5-6:low", "design": "devin:gemini-4-neon-high" },
          "providers": { "custom": { "base_url": "http://localhost:8787/v1" } }
        }
        """
        let result = try BloodModelsFile.apply(Data(json.utf8), to: AgentModelsSettingsProfile()) { _ in true }

        XCTAssertEqual(result.profile.planningModelRaw, "devin_custom_gemini-4-neon-high")
        XCTAssertEqual(
            result.profile.additionalOracleModelRaws,
            ["custom_provider_my-model", "claude_code__claude-opus-5-6:high"]
        )
        XCTAssertEqual(result.profile.contextBuilderAgentRaw, "claudeCode")
        XCTAssertEqual(result.profile.contextBuilderModelsByAgent, ["claudeCode": "claude-sonnet-5-6:low"])
        XCTAssertEqual(result.profile.mcpAgentRoleOverrides, [
            "pair": "claudeCode:claude-opus-5-6:low",
            "design": "devin:gemini-4-neon-high"
        ])
        XCTAssertEqual(result.notes.count, 1, "The FX Blood substitution is reported: \(result.notes)")
    }

    func testAbsentAndUnrunnableEntriesKeepCurrentSettings() throws {
        let current = AgentModelsSettingsProfile(
            planningModelRaw: "custom_provider_kept",
            additionalOracleModelRaws: ["custom_provider_extra"],
            mcpAgentRoleOverrides: ["engineer": "devin:kept", "explore": "devin:explore"]
        )
        let json = #"{"oracle":{"primary":"openai/unknown"},"roles":{"engineer":"fxBlood:opencode-go/deepseek"}}"#
        let result = try BloodModelsFile.apply(Data(json.utf8), to: current) { $0 != "unknown" }

        XCTAssertEqual(result.profile, current)
        XCTAssertEqual(result.notes.count, 2, "\(result.notes)")
    }

    func testMalformedFileThrows() {
        XCTAssertThrowsError(
            try BloodModelsFile.apply(Data("{".utf8), to: AgentModelsSettingsProfile()) { _ in true }
        )
    }
}
