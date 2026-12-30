import Foundation
@testable import RepoPromptAIContracts
import XCTest

final class AntigravityModelSpecifierTests: XCTestCase {
    func testParsesAdvertisedEffortSuffixesAndLeavesOrchestratorsIntact() {
        let neon = AntigravityModelSpecifier(raw: "gemini-4-neon-xhigh")
        XCTAssertEqual(neon.baseModel, "gemini-4-neon")
        XCTAssertEqual(neon.effortRaw, "xhigh")
        XCTAssertEqual(neon.quotaGroup, "gemini")
        XCTAssertEqual(neon.quotaPoolID, "antigravity:gemini")
        XCTAssertEqual(neon.usagePeerClass, "strong")

        let carbon = AntigravityModelSpecifier(raw: "gemini-4-carbon-high")
        XCTAssertEqual(carbon.baseModel, "gemini-4-carbon")
        XCTAssertEqual(carbon.effortRaw, "high")
        XCTAssertEqual(carbon.quotaPoolID, "antigravity:gemini")
        XCTAssertEqual(carbon.usagePeerClass, "frontier")

        let helium = AntigravityModelSpecifier(raw: "gemini-helium-medium")
        XCTAssertEqual(helium.baseModel, "gemini-helium")
        XCTAssertEqual(helium.effortRaw, "medium")
        XCTAssertEqual(helium.usagePeerClass, "balanced")

        let hydrogen = AntigravityModelSpecifier(raw: "gemini-4-hydrogen-low")
        XCTAssertEqual(hydrogen.baseModel, "gemini-4-hydrogen")
        XCTAssertEqual(hydrogen.effortRaw, "low")
        XCTAssertEqual(hydrogen.usagePeerClass, "light")

        let opus3p = AntigravityModelSpecifier(raw: "claude-opus-5-5-high")
        XCTAssertEqual(opus3p.baseModel, "claude-opus-5-5")
        XCTAssertEqual(opus3p.effortRaw, "high")
        XCTAssertEqual(opus3p.quotaGroup, "3p")
        XCTAssertEqual(opus3p.quotaPoolID, "antigravity:3p")
        XCTAssertEqual(opus3p.usagePeerClass, "strong")

        let sonnet3p = AntigravityModelSpecifier(raw: "claude-sonnet-5-5-low")
        XCTAssertEqual(sonnet3p.baseModel, "claude-sonnet-5-5")
        XCTAssertEqual(sonnet3p.quotaPoolID, "antigravity:3p")
        XCTAssertEqual(sonnet3p.usagePeerClass, "balanced")

        let orchestrator = AntigravityModelSpecifier(raw: "gemini-pro-orchestrator-neon")
        XCTAssertEqual(orchestrator.baseModel, "gemini-pro-orchestrator-neon")
        XCTAssertNil(orchestrator.effortRaw)
        XCTAssertEqual(orchestrator.quotaGroup, "gemini")
        XCTAssertNil(orchestrator.usagePeerClass, "Specialized orchestrator models must not auto-substitute")

        let argon = AntigravityModelSpecifier(raw: "gemini-4-argon-high")
        XCTAssertEqual(argon.quotaGroup, "gemini-argon-wtu")
        XCTAssertEqual(argon.quotaPoolID, "antigravity:gemini-argon-wtu")
        XCTAssertNil(argon.usagePeerClass, "Argon WTU remains unmapped until explicitly classified")

        let defaultSpec = AntigravityModelSpecifier(raw: "default")
        XCTAssertNil(defaultSpec.baseModel)
        XCTAssertNil(defaultSpec.quotaGroup)
    }

    func testEffortLadderMatchesExactAndClampsToNearestSupportedLevel() {
        let claudeLevels = ["low", "medium", "high", "xhigh", "max"]
        let agyClaudeLevels = ["low", "medium", "high"]
        let codexLevels = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"]

        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "high", among: claudeLevels), "high")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "ultra", among: claudeLevels), "max")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "persistent", among: claudeLevels), "max")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "minimal", among: claudeLevels), "low")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "none", among: claudeLevels), "low")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "xhigh", among: agyClaudeLevels), "high")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "max", among: agyClaudeLevels), "high")
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "x-high", among: codexLevels), "xhigh")
        // Equidistant tie between low (rank 2) and high (rank 4) for medium (rank 3) breaks downward.
        XCTAssertEqual(AgentEffortLadder.nearestMatch(to: "medium", among: ["low", "high"]), "low")
        XCTAssertNil(AgentEffortLadder.nearestMatch(to: nil, among: claudeLevels))
        XCTAssertNil(AgentEffortLadder.nearestMatch(to: "high", among: []))
    }
}
