import RepoPromptAIContracts
import XCTest

final class AgentModelOptionLabelsTests: XCTestCase {
    private func option(_ raw: String, _ label: String) -> AgentModelOption {
        .init(rawValue: raw, displayName: label, description: nil, isPlaceholderDefault: false, isProviderDefault: false)
    }

    func testCapturedLabelsPreserveFirstMatchAndUnicode() {
        let ascii = AgentModelOptionLabels([option("Foo", "First"), option("foo", "Second")])
        XCTAssertEqual(ascii.label(for: " foo "), "First")
        XCTAssertEqual(ascii.label(for: "  "), "  ")
        XCTAssertEqual(ascii.label(for: "Unknown"), "Unknown")
        let options = [option("Straße", "Original"), option("STRASSE", "Other")]
        let unicode = AgentModelOptionLabels(options)
        XCTAssertEqual(unicode.label(for: "STRASSE"), options.first { $0.rawValue.caseInsensitiveCompare("STRASSE") == .orderedSame }?.displayName)
    }
}

final class AgentModelOptionOrderingTests: XCTestCase {
    func testScalarOrderingUsesAsciiFoldThenRawScalarTieBreak() {
        XCTAssertEqual(
            ModelPickerStringOrdering.compare("GPT-5", "gpt-5", caseInsensitiveASCII: true),
            .orderedAscending
        )
        XCTAssertEqual(
            ["ı", "i", "I"].sorted { ModelPickerStringOrdering.precedes($0, $1) },
            ["I", "i", "ı"]
        )
    }

    func testCodexMaxFamilyTokenIsNotParsedAsReasoningEffort() {
        let base = CodexModelSpecifier(raw: "gpt-5.1-codex-max", catalogRecords: { [] })
        XCTAssertEqual(base.baseModel, "gpt-5.1-codex-max")
        XCTAssertNil(base.reasoningEffort)

        let high = CodexModelSpecifier(raw: "gpt-5.1-codex-max-high", catalogRecords: { [] })
        XCTAssertEqual(high.baseModel, "gpt-5.1-codex-max")
        XCTAssertEqual(high.reasoningEffort, .high)
    }
}
