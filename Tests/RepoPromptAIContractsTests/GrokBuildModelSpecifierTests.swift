import Foundation
import RepoPromptAIContracts
import XCTest

final class GrokBuildModelSpecifierTests: XCTestCase {
    func testCompoundRawAndResolvedEffort() {
        let bare = GrokBuildModelSpecifier(baseModel: "grok-4.6", reasoningEffort: nil)
        XCTAssertEqual(bare.compoundRaw, "grok-4.6")
        XCTAssertEqual(bare.resolvedEffort(defaultEffort: .medium), .medium)
        XCTAssertNil(bare.resolvedEffort(defaultEffort: nil))

        let explicit = GrokBuildModelSpecifier(baseModel: "grok-4.6", reasoningEffort: .high)
        XCTAssertEqual(explicit.compoundRaw, "grok-4.6-high")
        XCTAssertEqual(explicit.resolvedEffort(defaultEffort: .low), .high)
    }

    func testDecomposeUsesRecordedProvenanceWithoutSuffixGuessing() throws {
        let baseWithSuffix = AgentModelOption(
            rawValue: "grok-next-high",
            displayName: "Grok Next High",
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: false
        )
        let base = AgentModelOption(
            rawValue: "grok-4.6",
            displayName: "Grok 4.6",
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: true
        )
        let variant = AgentModelOption(
            rawValue: "grok-4.6-low",
            displayName: "Grok 4.6 (Low)",
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: false,
            effortVariant: AgentModelEffortVariant(baseModelRaw: "grok-4.6", reasoningEffort: .low)
        )
        let orphanedVariant = AgentModelOption(
            rawValue: "missing-base-high",
            displayName: "Orphan",
            description: nil,
            isPlaceholderDefault: false,
            isProviderDefault: false,
            effortVariant: AgentModelEffortVariant(baseModelRaw: "missing-base", reasoningEffort: .high)
        )
        let options = [baseWithSuffix, base, variant, orphanedVariant]

        let suffixModel = try XCTUnwrap(GrokBuildModelSpecifier.decompose(raw: " GROK-NEXT-HIGH ", options: options))
        XCTAssertEqual(suffixModel.base, baseWithSuffix)
        XCTAssertNil(suffixModel.explicitEffort)

        let decomposed = try XCTUnwrap(GrokBuildModelSpecifier.decompose(raw: "grok-4.6-low", options: options))
        XCTAssertEqual(decomposed.base, base)
        XCTAssertEqual(decomposed.explicitEffort, .low)

        XCTAssertNil(GrokBuildModelSpecifier.decompose(raw: "missing-base-high", options: options))
        XCTAssertNil(GrokBuildModelSpecifier.decompose(raw: "unknown-model", options: options))
    }
}
