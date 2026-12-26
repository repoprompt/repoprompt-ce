import RepoPromptAIContracts
import XCTest

final class ModelMentionTests: XCTestCase {
    func testOrderedTokenPrefixesRetainShorterMatchesWithoutReusingTokens() {
        XCTAssertTrue(ModelMentionSearch.matchesTokenBoundaryShorthand(query: "abc", tokens: ["ab", "bc"]))
        XCTAssertTrue(ModelMentionSearch.matchesTokenBoundaryShorthand(query: "op46", tokens: ["claude", "opus", "4", "6"]))
        XCTAssertFalse(ModelMentionSearch.matchesTokenBoundaryShorthand(query: "oo", tokens: ["opus"]))
        XCTAssertFalse(ModelMentionSearch.matchesTokenBoundaryShorthand(query: "push", tokens: ["claude", "opus"]))
        XCTAssertFalse(ModelMentionSearch.matchesTokenBoundaryShorthand(
            query: String(repeating: "a", count: 18) + "b",
            tokens: Array(repeating: "a", count: 36)
        ))
    }

    func testModelTokensRoundTripProviderSyntaxAndRespectEscapedPaths() {
        let text = "🍊 @claudeCode:opus[1m]. @openRouter:org/name:free, @codexExec\\:file.swift user@codexExec:fake @ollama:local:8b!"
        let tokens = ModelMentionToken.candidates(in: text)
        XCTAssertEqual(tokens.map(\.id), ["claudeCode:opus[1m]", "openRouter:org/name:free", "ollama:local:8b"])
        XCTAssertEqual(tokens.map { String(text[$0.range]) }, tokens.map { "@" + $0.id })
        for invalid in ["abc:", "abc:my model", "provider:file\nother", "x:[unterminated", "x:a\\:b", "x:@y", "x:</tagged_models>"] {
            XCTAssertFalse(ModelMentionToken.isRepresentable(invalid), invalid)
        }
    }

    func testSearchKeepsSourceIndicesAndLimitsTheRankedResults() async {
        let inputs = ["gpt-5.4-mini", "gpt-5.4", "gpt-5.4-nano"].enumerated().map { index, raw in
            ModelMentionSearch.Input(
                compoundID: "openAI:" + raw, displayName: raw, providerDisplayName: "OpenAI",
                providerID: "openAI", modelRaw: raw, isAgentProvider: false,
                isProviderDefault: false, isActiveProvider: false, catalogOrder: index
            )
        }
        let index = await ModelMentionSearch.prepare(inputs)
        let matches = await index.ranked(for: "gpt-5.4", limit: 2)
        XCTAssertEqual(matches.map(\.index), [1, 0])
        let mismatched = await index.ranked(for: "anthropic:gpt", limit: 4)
        XCTAssertTrue(mismatched.isEmpty)
    }
}
