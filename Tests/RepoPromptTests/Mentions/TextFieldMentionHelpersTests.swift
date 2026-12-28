import AppKit
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class TextFieldMentionHelpersTests: XCTestCase {
    func testFileTagClickThenAcceptCommitsClickedSuggestion() {
        let first = MentionSuggestion(
            displayName: "First.swift",
            relativePath: "Sources/First.swift",
            kind: .file
        )
        let second = MentionSuggestion(
            displayName: "Second.swift",
            relativePath: "Sources/Second.swift",
            kind: .file
        )
        let textView = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        textView.string = "@s"
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        let helper = FileTagMentionHelper()
        helper.setSelectionStateForTesting(
            suggestions: [first, second],
            highlightedIndex: 0,
            triggerRange: NSRange(location: 0, length: 2), textView: textView
        )
        var committed: MentionSuggestion?

        helper.clickSuggestionForTesting(at: 1)
        let handled = helper.handleCommandIfNeeded(
            textView: textView,
            commandSelector: #selector(NSResponder.insertTab(_:)),
            enabled: true,
            onCommit: { committed = $0 }
        )

        XCTAssertTrue(handled)
        XCTAssertEqual(committed, second)
        XCTAssertEqual(textView.string, "@Sources/Second.swift ")
    }

    func testSlashEnterPreservesExactCommandEvenWhenAnotherRowIsHighlighted() {
        let textView = Self.makeSlashTriggerTextView()
        textView.string = "/compact"
        textView.setSelectedRange(NSRange(location: 8, length: 0))
        let helper = SlashSkillMentionHelper()
        helper.setSelectionStateForTesting(suggestions: [
            MentionSuggestion(displayName: "/compact-review", relativePath: "compact-review", kind: .skill),
            MentionSuggestion(displayName: "/compact", relativePath: "compact", kind: .skill, submitsOnExactEnter: true)
        ], triggerRange: NSRange(location: 0, length: 8), query: "compact")

        XCTAssertFalse(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
        XCTAssertEqual(textView.string, "/compact")
        XCTAssertTrue(helper.suggestionsForTesting.isEmpty)
    }

    func testSlashEnterDoesNotAcceptStaleSuggestionsAfterTypingExactCommand() {
        let textView = Self.makeSlashTriggerTextView()
        textView.string = "/compact"
        textView.setSelectedRange(NSRange(location: 8, length: 0))
        let helper = SlashSkillMentionHelper()
        helper.setSelectionStateForTesting(suggestions: [
            MentionSuggestion(displayName: "/code-review", relativePath: "code-review", kind: .skill)
        ], triggerRange: NSRange(location: 0, length: 3), query: "co")

        XCTAssertFalse(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
        XCTAssertEqual(textView.string, "/compact")
    }

    func testSlashEnterRejectsStaleQueryEvenWhenTokenLengthIsUnchanged() {
        let textView = Self.makeSlashTriggerTextView()
        textView.string = "/compact"
        textView.setSelectedRange(NSRange(location: 8, length: 0))
        let helper = SlashSkillMentionHelper()
        helper.setSelectionStateForTesting(suggestions: [
            MentionSuggestion(displayName: "/collect", relativePath: "collect", kind: .skill)
        ], triggerRange: NSRange(location: 0, length: 8), query: "collect")

        XCTAssertFalse(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
        XCTAssertEqual(textView.string, "/compact")
    }

    func testSlashPartialEnterAndExactTabStillCompleteSuggestion() {
        for (input, selector) in [("/com", #selector(NSResponder.insertNewline(_:))), ("/compact", #selector(NSResponder.insertTab(_:)))] {
            let textView = Self.makeSlashTriggerTextView()
            textView.string = input
            textView.setSelectedRange(NSRange(location: input.utf16.count, length: 0))
            let helper = SlashSkillMentionHelper()
            helper.setSelectionStateForTesting(suggestions: [
                MentionSuggestion(displayName: "/compact", relativePath: "compact", kind: .skill, submitsOnExactEnter: true)
            ], triggerRange: NSRange(location: 0, length: input.utf16.count), query: String(input.dropFirst()))

            XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: selector, enabled: true))
            XCTAssertEqual(textView.string, "/compact ")
        }
    }

    func testSlashEnterHonorsArrowSelectedLongerCommand() {
        let textView = Self.makeSlashTriggerTextView()
        textView.string = "/review"
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        let helper = SlashSkillMentionHelper()
        helper.setSelectionStateForTesting(suggestions: [
            MentionSuggestion(displayName: "/review", relativePath: "review", kind: .skill, submitsOnExactEnter: true),
            MentionSuggestion(displayName: "/review-pr", relativePath: "review-pr", kind: .skill, submitsOnExactEnter: true)
        ], triggerRange: NSRange(location: 0, length: 7), query: "review")
        XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.moveDown(_:)), enabled: true))
        XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
        XCTAssertEqual(textView.string, "/review-pr ")
    }

    func testPendingRefreshCannotOverwriteArrowSelection() async throws {
        let textView = Self.makeSlashTriggerTextView()
        textView.string = "/review"
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        let helper = SlashSkillMentionHelper()
        let requested = expectation(description: "pending suggestions request")
        var continuation: CheckedContinuation<[MentionSuggestion], Never>?
        defer {
            continuation?.resume(returning: [])
            helper.dismiss()
        }
        helper.configure(textView: textView, enabled: true, suggestionsProvider: { _ in
            await withCheckedContinuation {
                continuation = $0
                requested.fulfill()
            }
        })
        await fulfillment(of: [requested], timeout: 2)
        let pendingTask = try XCTUnwrap(helper.suggestionTaskForTesting)
        let rows = [
            MentionSuggestion(displayName: "/review", relativePath: "review", kind: .skill, submitsOnExactEnter: true),
            MentionSuggestion(displayName: "/review-pr", relativePath: "review-pr", kind: .skill, submitsOnExactEnter: true)
        ]
        helper.setSelectionStateForTesting(suggestions: rows, triggerRange: NSRange(location: 0, length: 4), query: "rev")
        XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.moveDown(_:)), enabled: true))
        continuation?.resume(returning: rows)
        continuation = nil
        await pendingTask.value
        XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
        XCTAssertEqual(textView.string, "/review-pr ")
    }

    func testStalePartialEnterAndTabStillCompleteMatchingRow() {
        for path in ["review", "skill:review", "code-review"] {
            for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:))] {
                let textView = Self.makeSlashTriggerTextView()
                textView.string = "/rev"
                textView.setSelectedRange(NSRange(location: 4, length: 0))
                let helper = SlashSkillMentionHelper()
                helper.setSelectionStateForTesting(suggestions: [
                    MentionSuggestion(displayName: "/\(path)", relativePath: path, kind: .skill)
                ], triggerRange: NSRange(location: 0, length: 3), query: "re")
                XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: selector, enabled: true))
                XCTAssertEqual(textView.string, "/\(path) ")
            }
        }
    }

    func testCodexComputerUseExactEnterStillCompletesInsteadOfSending() {
        let textView = Self.makeSlashTriggerTextView()
        textView.string = "/computer-use"
        textView.setSelectedRange(NSRange(location: 13, length: 0))
        let helper = SlashSkillMentionHelper()
        helper.setSelectionStateForTesting(suggestions: [
            MentionSuggestion(displayName: "/computer-use", relativePath: "computer-use", kind: .skill)
        ], triggerRange: NSRange(location: 0, length: 13), query: "computer-use")
        XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
        XCTAssertEqual(textView.string, "/computer-use ")
    }

    func testClaudeArgumentHintAndRuntimeSkillKeepExactEnterInCompletion() {
        let rows = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: [
            .init(name: "review", description: "Review file", argumentHint: "<file>", builtin: true),
            .init(name: "review-skill", description: "Skill", argumentHint: "")
        ], canCompact: false)
        for row in rows {
            let textView = Self.makeSlashTriggerTextView()
            let input = "/\(row.relativePath)"
            textView.string = input
            textView.setSelectedRange(NSRange(location: input.utf16.count, length: 0))
            let helper = SlashSkillMentionHelper()
            helper.setSelectionStateForTesting(suggestions: [row], triggerRange: NSRange(location: 0, length: input.utf16.count), query: row.relativePath)
            XCTAssertTrue(helper.handleCommandIfNeeded(textView: textView, commandSelector: #selector(NSResponder.insertNewline(_:)), enabled: true))
            XCTAssertEqual(textView.string, input + " ")
        }
        XCTAssertEqual(rows.count, 2)
    }

    func testSlashSkillConfigurationOutcomeOnlyActivatesOnAnOffToOnTransition() {
        XCTAssertEqual(
            SlashSkillMentionHelper.configurationOutcome(
                enabled: true,
                hasSuggestionsProvider: true,
                isProviderConfigured: false
            ),
            .activate
        )
        XCTAssertEqual(
            SlashSkillMentionHelper.configurationOutcome(
                enabled: true,
                hasSuggestionsProvider: true,
                isProviderConfigured: true
            ),
            .adoptProvider
        )
        XCTAssertEqual(
            SlashSkillMentionHelper.configurationOutcome(
                enabled: false,
                hasSuggestionsProvider: true,
                isProviderConfigured: true
            ),
            .deactivate
        )
        XCTAssertEqual(
            SlashSkillMentionHelper.configurationOutcome(
                enabled: true,
                hasSuggestionsProvider: false,
                isProviderConfigured: true
            ),
            .deactivate
        )
    }

    func testSlashSkillFirstConfigureRefreshesSuggestionsOnce() async {
        let textView = Self.makeSlashTriggerTextView()
        let provider = CountingSlashSkillProvider()
        let helper = SlashSkillMentionHelper()

        await provider.expectRequest(in: self, description: "first configure refresh") {
            helper.configure(textView: textView, enabled: true, suggestionsProvider: provider.suggestions)
        }

        XCTAssertEqual(provider.requestCount, 1)
    }

    func testSlashSkillRepeatedConfigureDoesNotRefreshPerRender() async {
        let textView = Self.makeSlashTriggerTextView()
        let provider = CountingSlashSkillProvider()
        let helper = SlashSkillMentionHelper()

        await provider.expectRequest(in: self, description: "first configure refresh") {
            helper.configure(textView: textView, enabled: true, suggestionsProvider: provider.suggestions)
        }

        // SwiftUI reruns updateNSView on every keystroke with a freshly allocated provider closure.
        await provider.expectNoRequest(in: self, description: "per-keystroke rerender refresh") {
            for _ in 0 ..< 8 {
                helper.configure(
                    textView: textView,
                    enabled: true,
                    suggestionsProvider: provider.suggestions
                )
            }
        }

        XCTAssertEqual(provider.requestCount, 1)
    }

    func testSlashSkillReenablingAfterDisableRefreshesAgain() async {
        let textView = Self.makeSlashTriggerTextView()
        let provider = CountingSlashSkillProvider()
        let helper = SlashSkillMentionHelper()

        await provider.expectRequest(in: self, description: "first configure refresh") {
            helper.configure(textView: textView, enabled: true, suggestionsProvider: provider.suggestions)
        }

        await provider.expectNoRequest(in: self, description: "disabled refresh") {
            helper.configure(textView: textView, enabled: false, suggestionsProvider: nil)
        }

        await provider.expectRequest(in: self, description: "re-enable refresh") {
            helper.configure(textView: textView, enabled: true, suggestionsProvider: provider.suggestions)
        }

        XCTAssertEqual(provider.requestCount, 2)
    }

    func testSlashSkillAdoptsReplacementProviderOnTheNextRefresh() async {
        let textView = Self.makeSlashTriggerTextView()
        let original = CountingSlashSkillProvider()
        let replacement = CountingSlashSkillProvider()
        let helper = SlashSkillMentionHelper()

        await original.expectRequest(in: self, description: "first configure refresh") {
            helper.configure(textView: textView, enabled: true, suggestionsProvider: original.suggestions)
        }

        helper.configure(textView: textView, enabled: true, suggestionsProvider: replacement.suggestions)
        await replacement.expectRequest(in: self, description: "replacement provider refresh") {
            helper.scheduleRefresh(for: textView, immediate: true, enabled: true, isActive: true)
        }

        XCTAssertEqual(original.requestCount, 1)
        XCTAssertEqual(replacement.requestCount, 1)
    }

    private static func makeSlashTriggerTextView() -> AttachmentAwareTextView {
        let textView = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        textView.string = "/de"
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        return textView
    }
}

@MainActor
private final class CountingSlashSkillProvider {
    private(set) var requestCount = 0
    private var onRequest: (() -> Void)?

    func suggestions(for _: String) async -> [MentionSuggestion] {
        requestCount += 1
        onRequest?()
        return []
    }

    /// Runs `operation` and waits for exactly one suggestions request to land.
    func expectRequest(
        in testCase: XCTestCase,
        description: String,
        operation: () -> Void
    ) async {
        let expectation = testCase.expectation(description: description)
        expectation.assertForOverFulfill = true
        onRequest = { expectation.fulfill() }
        defer { onRequest = nil }
        operation()
        await testCase.fulfillment(of: [expectation], timeout: 2)
    }

    /// Runs `operation` and asserts no suggestions request lands, waiting past the typing debounce.
    func expectNoRequest(
        in testCase: XCTestCase,
        description: String,
        operation: () -> Void
    ) async {
        let expectation = testCase.expectation(description: description)
        expectation.isInverted = true
        onRequest = { expectation.fulfill() }
        defer { onRequest = nil }
        operation()
        await testCase.fulfillment(of: [expectation], timeout: 0.3)
    }
}

@MainActor
private final class DelayedSuggestionProvider {
    let initial: [MentionSuggestion]
    let refreshed: [MentionSuggestion]
    private var continuation: CheckedContinuation<[MentionSuggestion], Never>?
    private(set) var callCount = 0

    init(initial: [MentionSuggestion], refreshed: [MentionSuggestion]) {
        self.initial = initial
        self.refreshed = refreshed
    }

    func suggestions(for _: String) async -> [MentionSuggestion] {
        callCount += 1
        if callCount == 1 {
            return initial
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func completeRefresh() {
        continuation?.resume(returning: refreshed)
        continuation = nil
    }
}

@MainActor
final class AgentModelTagSuggestionServiceTests: XCTestCase {
    private func sampleCandidates() -> [AgentModelTagCandidate] {
        [
            AgentModelTagCandidate(
                compoundID: "claudeCode:claude-opus-5-6",
                displayName: "Claude Opus 5.6",
                providerDisplayName: "Claude Code",
                providerID: "claudeCode",
                modelRaw: "claude-opus-5-6",
                iconSystemName: "cpu",
                source: .agentProvider(.claudeCode),
                isProviderDefault: false,
                isActiveProvider: false,
                catalogOrder: 0
            ),
            AgentModelTagCandidate(
                compoundID: "claudeCode:claude-opus-5-5",
                displayName: "Claude Opus 5.5",
                providerDisplayName: "Claude Code",
                providerID: "claudeCode",
                modelRaw: "claude-opus-5-5",
                iconSystemName: "cpu",
                source: .agentProvider(.claudeCode),
                isProviderDefault: false,
                isActiveProvider: false,
                catalogOrder: 1
            ),
            AgentModelTagCandidate(
                compoundID: "claudeCode:sonnet",
                displayName: "Claude Sonnet 5.5",
                providerDisplayName: "Claude Code",
                providerID: "claudeCode",
                modelRaw: "sonnet",
                iconSystemName: "cpu",
                source: .agentProvider(.claudeCode),
                isProviderDefault: true,
                isActiveProvider: false,
                catalogOrder: 2
            ),
            AgentModelTagCandidate(
                compoundID: "grokBuild:claude-opus-5-6",
                displayName: "Claude Opus 5.6",
                providerDisplayName: "Grok Build",
                providerID: "grokBuild",
                modelRaw: "claude-opus-5-6",
                iconSystemName: "bolt.circle.fill",
                source: .agentProvider(.grokBuild),
                isProviderDefault: false,
                isActiveProvider: false,
                catalogOrder: 3
            ),
            AgentModelTagCandidate(
                compoundID: "codexExec:gpt-5.4",
                displayName: "GPT-5.4",
                providerDisplayName: "Codex CLI",
                providerID: "codexExec",
                modelRaw: "gpt-5.4",
                iconSystemName: "terminal",
                source: .agentProvider(.codexExec),
                isProviderDefault: true,
                isActiveProvider: false,
                catalogOrder: 4
            ),
            AgentModelTagCandidate(
                compoundID: "openAI:gpt-5.4-high",
                displayName: "GPT-5.4 High",
                providerDisplayName: "OpenAI",
                providerID: "openAI",
                modelRaw: "gpt-5.4-high",
                iconSystemName: "sparkles",
                source: .oracleAPI(.openAI),
                isProviderDefault: false,
                isActiveProvider: false,
                catalogOrder: 5
            ),
            AgentModelTagCandidate(
                compoundID: "gemini:gemini-3-flash-preview",
                displayName: "Gemini 3 Flash",
                providerDisplayName: "Gemini",
                providerID: "gemini",
                modelRaw: "gemini-3-flash-preview",
                iconSystemName: "sparkles",
                source: .oracleAPI(.gemini),
                isProviderDefault: false,
                isActiveProvider: false,
                catalogOrder: 6
            )
        ]
    }

    func testShortQueriesMatchModelsQuicklyAndPreserveCatalogOrder() async {
        let candidates = sampleCandidates()
        let service = AgentModelTagSuggestionService(candidatesProvider: { candidates })

        let opusMatches = await service.scoredSuggestions(for: "opus", limit: 10)
        XCTAssertEqual(
            opusMatches.map(\.suggestion.relativePath),
            [
                "claudeCode:claude-opus-5-6",
                "claudeCode:claude-opus-5-5",
                "grokBuild:claude-opus-5-6"
            ]
        )
        XCTAssertEqual(opusMatches.first?.suggestion.kind, .model)
        XCTAssertEqual(opusMatches.first?.suggestion.subtitle, "Claude Code")

        // 2-3 character queries surface the right model immediately
        let opMatches = await service.scoredSuggestions(for: "op", limit: 5)
        XCTAssertEqual(opMatches.first?.suggestion.relativePath, "claudeCode:claude-opus-5-6")

        let sonMatches = await service.scoredSuggestions(for: "son", limit: 5)
        XCTAssertEqual(sonMatches.first?.suggestion.relativePath, "claudeCode:sonnet")

        let gpt54Matches = await service.scoredSuggestions(for: "gpt54", limit: 5)
        XCTAssertEqual(
            gpt54Matches.map(\.suggestion.relativePath),
            ["codexExec:gpt-5.4", "openAI:gpt-5.4-high"]
        )

        // Token-boundary shorthand like @co or @g54 works cleanly
        let coMatches = await service.scoredSuggestions(for: "co", limit: 5)
        XCTAssertTrue(coMatches.contains { $0.suggestion.relativePath == "claudeCode:claude-opus-5-6" })

        let g54Matches = await service.scoredSuggestions(for: "g54", limit: 5)
        XCTAssertEqual(g54Matches.first?.suggestion.relativePath, "codexExec:gpt-5.4")
    }

    func testProviderColonSyntaxTargetsSpecificProvider() async {
        let candidates = sampleCandidates()
        let service = AgentModelTagSuggestionService(candidatesProvider: { candidates })

        let grokOpus = await service.scoredSuggestions(for: "grok:opus", limit: 10)
        XCTAssertEqual(grokOpus.map(\.suggestion.relativePath), ["grokBuild:claude-opus-5-6"])

        let claudeAll = await service.scoredSuggestions(for: "claude:", limit: 10)
        // Provider default leads on `provider:`, followed by remaining models in catalog order
        XCTAssertEqual(
            claudeAll.map(\.suggestion.relativePath),
            [
                "claudeCode:sonnet",
                "claudeCode:claude-opus-5-6",
                "claudeCode:claude-opus-5-5"
            ]
        )
    }

    func testFilenameQueriesDoNotProduceModelFalsePositives() async {
        let candidates = sampleCandidates()
        let service = AgentModelTagSuggestionService(candidatesProvider: { candidates })

        let results0 = await service.scoredSuggestions(for: "Package.swift", limit: 10)
        XCTAssertTrue(results0.isEmpty)
        let results1 = await service.scoredSuggestions(for: "push-phone.sh", limit: 10)
        XCTAssertTrue(results1.isEmpty)
        let results2 = await service.scoredSuggestions(for: "AgentComposerView.swift", limit: 10)
        XCTAssertTrue(results2.isEmpty)
        let results3 = await service.scoredSuggestions(for: "README.md", limit: 10)
        XCTAssertTrue(results3.isEmpty)
    }

    func testSessionCacheAvoidsRebuildingCandidatesAcrossKeystrokes() async {
        var providerInvocations = 0
        let candidates = sampleCandidates()
        let service = AgentModelTagSuggestionService(candidatesProvider: {
            providerInvocations += 1
            return candidates
        })

        _ = await service.scoredSuggestions(for: "o", limit: 5)
        _ = await service.scoredSuggestions(for: "op", limit: 5)
        _ = await service.scoredSuggestions(for: "opu", limit: 5)
        _ = await service.scoredSuggestions(for: "opus", limit: 5)
        XCTAssertEqual(providerInvocations, 1)

        service.invalidateCache()
        _ = await service.scoredSuggestions(for: "son", limit: 5)
        XCTAssertEqual(providerInvocations, 2)
    }

    func testEmptyQueryRespectsAdjustablePolicy() async {
        let candidates = sampleCandidates()
        let defaultService = AgentModelTagSuggestionService(candidatesProvider: { candidates })
        let empty = await defaultService.scoredSuggestions(for: "", limit: 5)
        XCTAssertTrue(empty.isEmpty)

        var emptyEnabledPolicy = AgentModelTagPolicy.default
        emptyEnabledPolicy.includeModelsOnEmptyQuery = true
        let emptyEnabledService = AgentModelTagSuggestionService(
            candidatesProvider: { candidates },
            policy: emptyEnabledPolicy
        )
        let top = await emptyEnabledService.scoredSuggestions(for: "", limit: 3)
        XCTAssertEqual(top.count, 3)
    }

    func testSnapshotBuilderCombinesAgentAndOracleModelsWithoutDuplicatingCLIProviders() {
        let built = AgentModelTagSnapshotBuilder.buildCandidates(
            availableAgents: [.claudeCode, .grokBuild],
            selectedAgent: .claudeCode,
            modelOptions: { agent, _ in
                switch agent {
                case .claudeCode:
                    [
                        AgentModelOption(
                            rawValue: "default",
                            displayName: "Default",
                            description: nil,
                            isPlaceholderDefault: true,
                            isProviderDefault: true
                        ),
                        AgentModelOption(
                            rawValue: "opus",
                            displayName: "Claude Opus",
                            description: nil,
                            isPlaceholderDefault: false,
                            isProviderDefault: false
                        )
                    ]
                case .grokBuild:
                    [
                        AgentModelOption(
                            rawValue: "claude-opus-4-6",
                            displayName: "Claude Opus 4.6",
                            description: nil,
                            isPlaceholderDefault: false,
                            isProviderDefault: false
                        )
                    ]
                default:
                    []
                }
            },
            oracleModels: [
                .claudeCodeOpus, // CLI provider: must be skipped to prevent duplicate CLI entries
                .gpt54High, // Direct OpenAI API model: must be included
                .gemini3FlashPreview // Unavailable in this fixture: must be filtered out
            ],
            isOracleModelAvailable: { model in
                model != .gemini3FlashPreview
            }
        )

        XCTAssertEqual(
            built.map(\.compoundID),
            [
                "claudeCode:opus",
                "grokBuild:claude-opus-4-6",
                "openAI:gpt-5.4-high"
            ]
        )
        XCTAssertEqual(built[0].isActiveProvider, true)
        XCTAssertEqual(built[2].providerDisplayName, "OpenAI")
    }

    func testMergerBalancesStrongModelsAndFilesInExpandedAndCompactModes() {
        let models = (1 ... 10).map { idx in
            ScoredMentionSuggestion(
                suggestion: MentionSuggestion(
                    displayName: "Claude Opus \(idx)",
                    relativePath: "claudeCode:opus-\(idx)",
                    kind: .model,
                    subtitle: "Claude Code",
                    commitDisplayText: "claudeCode:opus-\(idx)"
                ),
                score: 960,
                tieBreakerOrder: idx
            )
        }
        let weakFiles = [
            ScoredMentionSuggestion(
                suggestion: MentionSuggestion(displayName: "push-phone.sh", relativePath: "push-phone.sh", kind: .file),
                score: 500,
                tieBreakerOrder: 0
            ),
            ScoredMentionSuggestion(
                suggestion: MentionSuggestion(displayName: "Package.swift", relativePath: "Package.swift", kind: .file),
                score: 500,
                tieBreakerOrder: 1
            )
        ]

        // Expanded mode: up to 8 leading models, then matching files, then remaining models
        let expanded = AgentMentionMerger.merge(
            models: models,
            files: weakFiles,
            query: "opus",
            maxResults: 12
        )
        XCTAssertEqual(expanded.prefix(8).map(\.kind), Array(repeating: .model, count: 8))
        XCTAssertEqual(expanded[8].relativePath, "push-phone.sh")
        XCTAssertEqual(expanded[9].relativePath, "Package.swift")
        XCTAssertEqual(expanded[10].kind, .model)
        XCTAssertEqual(expanded[11].kind, .model)

        // Compact mode with strong file matches shares slots (3 models + 2 files)
        let strongFiles = [
            ScoredMentionSuggestion(
                suggestion: MentionSuggestion(displayName: "OpusHelper.swift", relativePath: "OpusHelper.swift", kind: .file),
                score: 900,
                tieBreakerOrder: 0
            ),
            ScoredMentionSuggestion(
                suggestion: MentionSuggestion(displayName: "OpusTypes.swift", relativePath: "OpusTypes.swift", kind: .file),
                score: 900,
                tieBreakerOrder: 1
            )
        ]
        let compact = AgentMentionMerger.merge(
            models: models,
            files: strongFiles,
            query: "opus",
            maxResults: 5
        )
        XCTAssertEqual(compact.map(\.kind), [.model, .model, .model, .file, .file])

        // Exact filename match (score 1000) leads when exactFileBeatsModel is enabled
        let exactFile = [
            ScoredMentionSuggestion(
                suggestion: MentionSuggestion(displayName: "opus.swift", relativePath: "opus.swift", kind: .file),
                score: 1000,
                tieBreakerOrder: 0
            )
        ]
        let withExactFile = AgentMentionMerger.merge(
            models: models,
            files: exactFile,
            query: "opus",
            maxResults: 5
        )
        XCTAssertEqual(withExactFile.first?.relativePath, "opus.swift")
        XCTAssertEqual(withExactFile[1].kind, .model)
    }

    func testModelCommitPreservesCompoundIDIncludingBracketsWithoutPathEscaping() {
        let modelSuggestion = MentionSuggestion(
            displayName: "Claude Opus (1M)",
            relativePath: "claudeCode:opus[1m]",
            kind: .model,
            subtitle: "Claude Code",
            commitDisplayText: "claudeCode:opus[1m]"
        )

        XCTAssertEqual(
            FileTagMentionHelper.committedReplacementText(for: modelSuggestion),
            "@claudeCode:opus[1m] "
        )

        let textView = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        textView.string = "ask @op"
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        let helper = FileTagMentionHelper()
        helper.setSelectionStateForTesting(
            suggestions: [modelSuggestion],
            highlightedIndex: 0,
            triggerRange: NSRange(location: 4, length: 3), textView: textView,
            catalog: { [self.opusCandidate] }
        )

        let handled = helper.handleCommandIfNeeded(
            textView: textView,
            commandSelector: #selector(NSResponder.insertTab(_:)),
            enabled: true,
            onCommit: nil
        )
        XCTAssertTrue(handled)
        XCTAssertEqual(textView.string, "ask @claudeCode:opus[1m] ")
    }

    private var opusCandidate: AgentModelTagCandidate {
        .init(
            compoundID: "claudeCode:opus[1m]", displayName: "Claude Opus (1M)", providerDisplayName: "Claude Code",
            providerID: "claudeCode", modelRaw: "opus[1m]", iconSystemName: "cpu", source: .agentProvider(.claudeCode)
        )
    }

    func testSendPathExcludesModelTagsFromFilePathsAndResolvesMetadata() throws {
        let draft = "Compare @Sources/App.swift using @claudeCode:opus[1m]. and @openAI:gpt-5.4-high @claudeCode:opus[1m]"
        let references = AgentModelMentions(draft: draft, files: []) { sampleCandidates() + [opusCandidate] }
        let message = references.appendingMetadata(to: references.providerText)
        XCTAssertEqual(AgentUserTurnPreparationPolicy.extractTaggedPaths(from: message), ["Sources/App.swift"])
        let block = try XCTUnwrap(references.metadata)
        XCTAssertTrue(block.contains("ask_oracle model: gpt-5.4-high"))
        XCTAssertEqual(block.components(separatedBy: "agent_run model_id: claudeCode:opus[1m]").count, 2)
        XCTAssertEqual(message.components(separatedBy: "<tagged_models>").count, 2)
        XCTAssertTrue(message.contains("`@claudeCode:opus[1m]`."))
    }

    func testUnknownModelAndMismatchedProviderNeverBecomeToolArguments() {
        let draft = "@anthropic:gpt-5.4-high @claudeCode:notes.swift @openAI:unknown @ollama:ollama_old"
        let references = AgentModelMentions(draft: draft, files: []) { sampleCandidates() }
        XCTAssertNil(references.metadata)
        XCTAssertEqual(references.providerText, draft)
        XCTAssertEqual(AgentUserTurnPreparationPolicy.extractTaggedPaths(from: references.providerText), [
            "anthropic:gpt-5.4-high", "claudeCode:notes.swift", "openAI:unknown", "ollama:ollama_old"
        ])
    }

    func testFileCollisionRetainsExplicitChoiceAndNeedsNoModelCatalog() {
        let path = "claudeCode:opus[1m]"
        let row = MentionSuggestion(displayName: path, relativePath: path, kind: .file)
        let models = [ScoredMentionSuggestion(suggestion: opusCandidate.makeSuggestion(), score: 1020, tieBreakerOrder: 0)]
        let files = [ScoredMentionSuggestion(suggestion: row, score: 1000, tieBreakerOrder: 0)]
        let merged = AgentMentionMerger.merge(models: models, files: files, query: path, maxResults: 5)
        XCTAssertEqual(merged.map(\.kind), [.file, .model])
        let picked = FileTagMentionHelper.committedReplacementText(for: row)
        XCTAssertEqual(picked, "@claudeCode\\:opus\\[1m\\] ")
        XCTAssertEqual(AgentUserTurnPreparationPolicy.extractTaggedPaths(from: picked), [path])
        let attachment = AgentTaggedFileAttachment(relativePath: "Sources/" + path, displayName: path)
        let both = AgentModelMentions(draft: picked + "@" + path, files: [attachment]) { [opusCandidate] }
        XCTAssertEqual(AgentUserTurnPreparationPolicy.extractTaggedPaths(from: both.providerText), [path])
        XCTAssertTrue(both.metadata?.contains("agent_run model_id: " + path) == true)
        for message in ["plain text", "@Sources/App.swift", picked, "@" + path] {
            let result = AgentModelMentions(draft: message, files: [attachment]) {
                XCTFail("No model lookup for text or explicit files")
                return []
            }
            XCTAssertNil(result.metadata)
            XCTAssertEqual(result.providerText, message)
        }
    }

    func testModelCommitRejectsEditedQueryOrRemovedChoice() {
        let candidate = opusCandidate
        for command in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:))] {
            for changed in [true, false] {
                let view = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
                view.string = "@op"
                view.setSelectedRange(NSRange(location: 3, length: 0))
                let helper = FileTagMentionHelper()
                helper.setSelectionStateForTesting(
                    suggestions: [candidate.makeSuggestion()], highlightedIndex: 0,
                    triggerRange: NSRange(location: 0, length: 3), textView: view,
                    catalog: { changed ? [candidate] : [] }
                )
                if changed {
                    view.string = "@so"
                    view.setSelectedRange(NSRange(location: 3, length: 0))
                }
                XCTAssertTrue(helper.handleCommandIfNeeded(
                    textView: view, commandSelector: command, enabled: true, onCommit: { _ in XCTFail("Stale selection") }
                ))
                XCTAssertEqual(view.string, changed ? "@so" : "@op")
                XCTAssertTrue(helper.suggestionsForTesting.isEmpty)
            }
        }
    }

    func testClickAfterSameLengthEditDismissesStaleRows() {
        let view = AttachmentAwareTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        view.string = "@op"
        view.setSelectedRange(NSRange(location: 3, length: 0))
        let helper = FileTagMentionHelper()
        helper.setSelectionStateForTesting(
            suggestions: [opusCandidate.makeSuggestion()], highlightedIndex: 0,
            triggerRange: NSRange(location: 0, length: 3), textView: view
        )
        view.string = "@so"
        view.setSelectedRange(NSRange(location: 3, length: 0))
        helper.clickSuggestionForTesting(at: 0)
        XCTAssertTrue(helper.suggestionsForTesting.isEmpty)
        XCTAssertEqual(view.string, "@so")
    }
}
