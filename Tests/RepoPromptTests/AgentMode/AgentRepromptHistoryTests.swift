import Foundation
import RepoPromptAIContracts
@testable import RepoPromptApp
import XCTest

final class AgentRepromptHistoryTests: XCTestCase {
    func testNoHistoryAndFewerThanTwoCompletedTurnsSendNothing() throws {
        XCTAssertTrue(AgentRepromptHistory.make(items: [], compactedAt: nil, hasActiveTurn: false).isEmpty)
        let one = turn("one", "reply")
        XCTAssertTrue(AgentRepromptHistory.make(items: one, compactedAt: nil, hasActiveTurn: false).isEmpty)
        XCTAssertTrue(AgentRepromptHistory.make(items: one + [.user("unfinished")], compactedAt: nil, hasActiveTurn: true).isEmpty)
        let message = try AgentRepromptService.message(for: .init(originalText: "first prompt"))
        XCTAssertFalse(message.conversationMessages[0].content.contains("recentChat"))
    }

    func testExternalInputDoesNotBecomeRepromptHistory() {
        let external: [AgentChatItem] = [.user("external task", externalInputMetadata: .init(origin: .externalClient, context: "reference")), .assistant("external answer")]
        let items = sequenced(turn("one", "reply one") + external + turn("two", "reply two"))
        let history = AgentRepromptHistory.make(items: items, compactedAt: nil, hasActiveTurn: false)
        XCTAssertEqual(history.map(\.user), ["one", "two"])
        XCTAssertEqual(history.map(\.assistant), ["reply one", "reply two"])
    }

    func testCanonicalCompletionProofIsRequiredWhenProvided() {
        let first = turn("one", "reply one")
        let second = turn("two", "reply two")
        XCTAssertTrue(AgentRepromptHistory.make(items: first + second, compactedAt: nil, hasActiveTurn: false, completedUserItemIDs: [first[0].id]).isEmpty)
        XCTAssertEqual(AgentRepromptHistory.make(items: first + second, compactedAt: nil, hasActiveTurn: false, completedUserItemIDs: [first[0].id, second[0].id]).count, 2)
    }

    /// An earlier turn is closed by the next user message and keeps no terminal state, so a
    /// `terminalState == .completed` proof would silently discard all history but the last turn.
    func testEveryClosedTurnOfARealTranscriptQualifiesAndAnActiveOneDoesNot() {
        let items = sequenced(turn("one", "reply one") + turn("two", "reply two") + turn("three", "reply three"))
        let closed = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        let ids = AgentRepromptHistory.closedRequestIDs(in: closed)
        XCTAssertEqual(AgentRepromptHistory.make(items: items, compactedAt: nil, hasActiveTurn: false, completedUserItemIDs: ids).map(\.user), ["one", "two", "three"])
        let running = AgentTranscriptIO.buildTranscript(from: items, terminalState: .running)
        XCTAssertEqual(AgentRepromptHistory.closedRequestIDs(in: running), [items[0].id, items[2].id])
    }

    func testTurnsRecordAttachmentNamesWithoutLocations() throws {
        let files: [AgentFileAttachment] = [
            .init(source: .localFile(path: "/secret/legacy.png")),
            .init(source: .localFile(path: "/secret/run.log"), kind: .text, fileName: "run.log", byteCount: 10)
        ]
        let tagged = [AgentTaggedFileAttachment(relativePath: "Sources/App.swift", displayName: "App.swift")]
        let items: [AgentChatItem] = turn("one", "reply") + [.user("look", attachments: files, taggedFileAttachments: tagged), .assistant("seen")]
        let history = AgentRepromptHistory.make(items: items, compactedAt: nil, hasActiveTurn: false)
        XCTAssertNil(history.first?.attachments)
        XCTAssertEqual(history.last?.attachments, [
            .init(name: "legacy.png", kind: "image"), .init(name: "run.log", kind: "text"), .init(name: "Sources/App.swift", kind: "taggedFile")
        ])
        XCTAssertFalse(try String(decoding: JSONEncoder().encode(history), as: UTF8.self).contains("secret"))
        let plain = AgentRepromptHistory.make(items: turn("one", "reply") + turn("two", "reply"), compactedAt: nil, hasActiveTurn: false)
        XCTAssertEqual(plain.count, 2)
        XCTAssertFalse(try String(decoding: JSONEncoder().encode(plain), as: UTF8.self).contains("attachments"))
    }

    func testAttachmentListIsBounded() {
        let tagged = (0 ..< 30).map { AgentTaggedFileAttachment(relativePath: "file\($0).swift", displayName: "") }
        XCTAssertEqual(AgentRepromptAttachment.list(files: [], tagged: tagged).count, AgentRepromptAttachment.limit)
        let long = [AgentTaggedFileAttachment(relativePath: String(repeating: "é", count: 500), displayName: "")]
        XCTAssertLessThanOrEqual(AgentRepromptAttachment.list(files: [], tagged: long)[0].name.utf8.count, 200)
    }

    func testWorstCaseEscapedNamesCostEntriesInsteadOfFailingTheRewrite() throws {
        let quotes = String(repeating: "\"", count: 200)
        let tagged = (0 ..< AgentRepromptAttachment.limit).map { AgentTaggedFileAttachment(relativePath: "\($0)" + quotes, displayName: "") }
        let list = AgentRepromptAttachment.list(files: [], tagged: tagged)
        XCTAssertGreaterThan(list.count, 0)
        XCTAssertLessThan(list.count, AgentRepromptAttachment.limit)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(list).count, AgentRepromptAttachment.maximumEncodedBytes)
        XCTAssertNoThrow(try AgentRepromptService.message(for: .init(originalText: "See these", attachments: list)))
    }

    func testAttachmentNamesNeverCarryALocation() {
        let files: [AgentFileAttachment] = [
            .init(source: .url("https://host.example/private/report.pdf?token=SECRET"), kind: .pdf),
            .init(source: .url("https://host.example/a%2Fsecret%2Fencoded.png")),
            .init(source: .url("https://host.example")),
            .init(source: .localFile(path: "/tmp/x.png"), fileName: "/Users/secret/recorded.png")
        ]
        let tagged = [
            AgentTaggedFileAttachment(relativePath: "/Users/secret/absolute.swift", displayName: ""),
            AgentTaggedFileAttachment(relativePath: "~/secret/home.swift", displayName: "")
        ]
        XCTAssertEqual(AgentRepromptAttachment.list(files: files, tagged: tagged).map(\.name), [
            "report.pdf", "encoded.png", "attachment", "recorded.png", "absolute.swift", "home.swift"
        ])
    }

    /// Fails closed: a receipt for the earlier payload cannot authorize attachment names.
    func testEarlierDisclosureReceiptDoesNotCoverTheCurrentPayload() throws {
        let suite = "AgentRepromptDisclosureMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "agentReprompt.rewriteRecipient.v3.route.recent-chat")
        XCTAssertFalse(AgentRepromptDisclosure.isAcknowledged(providerID: "route.recent-chat", defaults: defaults))
        AgentRepromptDisclosure.acknowledge(providerID: "route.recent-chat", defaults: defaults)
        XCTAssertTrue(AgentRepromptDisclosure.isAcknowledged(providerID: "route.recent-chat", defaults: defaults))
    }

    func testSessionTitleOmitsPlaceholders() {
        for placeholder in [nil, "", "  ", "New Chat", "untitled", "Agent Session", "T12"] {
            XCTAssertNil(AgentRepromptHistory.sessionTitle(placeholder), String(describing: placeholder))
        }
        XCTAssertEqual(AgentRepromptHistory.sessionTitle(" CI gating "), "CI gating")
        XCTAssertLessThanOrEqual(AgentRepromptHistory.sessionTitle(String(repeating: "x", count: 2000))?.utf8.count ?? .max, 256)
    }

    func testMarkdownDiffFenceVariantsAreExcludedFromHistory() {
        for (opening, closing) in [("~~~diff", "~~~"), ("````patch", "````"), ("   ```diff", "   ```"), ("> ~~~~DIFF", "> ~~~~"), ("```patch", "")] {
            let reply = "Keep this summary.\n\(opening)\nSECRET DIFF CONTENT\n\(closing)"
            let history = AgentRepromptHistory.make(items: turn("one", "reply") + turn("two", reply), compactedAt: nil, hasActiveTurn: false)
            XCTAssertEqual(history.count, 2)
            XCTAssertTrue(history.last?.assistant.contains("Keep this summary.") == true)
            XCTAssertFalse(history.last?.assistant.contains("SECRET") == true, opening)
        }
        for rawDiff in ["diff --git a/file b/file\nSECRET", "```\n--- a/file\n+++ b/file\nSECRET\n```"] {
            let history = AgentRepromptHistory.make(items: turn("one", "reply") + turn("two", rawDiff), compactedAt: nil, hasActiveTurn: false)
            XCTAssertEqual(history.last?.assistant, "[diff omitted]")
        }
        let code = "```swift\nlet value = 1\n```"
        let history = AgentRepromptHistory.make(items: turn("one", "reply") + turn("two", code), compactedAt: nil, hasActiveTurn: false)
        XCTAssertEqual(history.last?.assistant, code)
    }

    func testLastThreeTurnsUseBubbleTextAndFinalAssistantOnly() {
        var items = turn("old", "old reply") + turn("two", "reply two") + turn("three", "reply three")
        items += [
            .user("Approved rewritten words", attachments: [.init(source: .localFile(path: "/secret/image.png"))], dispatchedProviderText: "SYSTEM WORKFLOW WRAPPER"),
            .init(kind: .thinking, text: "secret thoughts"),
            .init(kind: .toolResult, text: "SECRET TOOL OUTPUT"),
            .assistantInline("commentary"),
            .assistant("intermediate"),
            .assistant("final reply", reasoning: "excluded reasoning")
        ]
        let history = AgentRepromptHistory.make(items: items, compactedAt: nil, hasActiveTurn: false)
        XCTAssertEqual(history.map(\.user), ["two", "three", "Approved rewritten words"])
        XCTAssertEqual(history.last?.assistant, "final reply")
        XCTAssertEqual(history.last?.attachments, [.init(name: "image.png", kind: "image")])
        let serialized = String(decoding: (try? JSONEncoder().encode(history)) ?? Data(), as: UTF8.self)
        for excluded in ["secret", "SECRET", "commentary", "intermediate", "WRAPPER", "excluded reasoning"] {
            XCTAssertFalse(serialized.contains(excluded))
        }
    }

    func testUTF8TrimmingPreservesStartEndAndDropsOldestWithinTotalCap() throws {
        let longReply = "START " + String(repeating: "é🙂", count: 1000) + " END"
        let trimmed = AgentRepromptHistory.trimmed(longReply, bytes: 1536)
        XCTAssertLessThanOrEqual(trimmed.utf8.count, 1536)
        XCTAssertTrue(trimmed.hasPrefix("START ") && trimmed.hasSuffix(" END"))
        XCTAssertFalse(trimmed.contains("�"))
        let items = turn("oldest" + String(repeating: "a", count: 3000), longReply)
            + turn("middle" + String(repeating: "b", count: 3000), longReply)
            + turn("latest" + String(repeating: "c", count: 3000), longReply)
        let history = AgentRepromptHistory.make(items: items, compactedAt: nil, hasActiveTurn: false)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(history).count, 8 * 1024)
        XCTAssertEqual(history.count, 1)
        XCTAssertTrue(history[0].user.hasPrefix("latest"))
    }

    func testOversizedNewestExchangeIsTrimmedRatherThanLeavingNoContext() throws {
        for fill in ["x", "\"", "é🙂"] {
            let spec = "SPEC START " + String(repeating: fill, count: 20000) + " SPEC END"
            let history = AgentRepromptHistory.make(items: turn("first", "reply one") + turn(spec, "reply two"), compactedAt: nil, hasActiveTurn: false)
            XCTAssertEqual(history.count, 1, fill)
            let kept = try XCTUnwrap(history.first)
            XCTAssertTrue(kept.user.hasPrefix("SPEC START") && kept.user.hasSuffix("SPEC END"), fill)
            XCTAssertEqual(kept.assistant, "reply two", fill)
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(history).count, 8 * 1024, fill)
            XCTAssertNoThrow(try AgentRepromptService.message(for: .init(originalText: "Proceed with that", recentChat: history)), fill)
        }
    }

    func testCompactionBoundaryAndDiffsAreExcluded() {
        let boundary = Date(timeIntervalSince1970: 100)
        let before = turn("before", "before reply", at: boundary.addingTimeInterval(-10))
        let after = turn("after one", "before\n```diff\nSECRET DIFF\n```\nafter", at: boundary.addingTimeInterval(1))
            + turn("after two", "new reply", at: boundary.addingTimeInterval(2))
        XCTAssertTrue(AgentRepromptHistory.make(items: before + Array(after.prefix(2)), compactedAt: boundary, hasActiveTurn: false).isEmpty)
        let history = AgentRepromptHistory.make(items: before + after, compactedAt: boundary, hasActiveTurn: false)
        XCTAssertEqual(history.map(\.user), ["after one", "after two"])
        XCTAssertFalse(history[0].assistant.contains("SECRET DIFF"))
    }

    private func turn(_ user: String, _ assistant: String, at date: Date = .now) -> [AgentChatItem] {
        [.init(timestamp: date, kind: .user, text: user), .init(timestamp: date.addingTimeInterval(0.001), kind: .assistant, text: assistant)]
    }

    private func sequenced(_ items: [AgentChatItem]) -> [AgentChatItem] {
        items.enumerated().map { index, item in
            var copy = item
            copy.sequenceIndex = index
            return copy
        }
    }
}

@MainActor
final class AgentRepromptModelPolicyTests: XCTestCase {
    func testAutomaticPrefersMatchingSubscriptionThenOtherSubscriptionBeforeAPI() {
        let claude = AgentRepromptModelPolicy.preferredClaude
        let codex = AgentRepromptModelPolicy.preferredCodex
        let models: [AIModel] = [.gpt61SolLow, claude, codex]
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .claudeCode, configured: models), claude)
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .codexExec, configured: models), codex)
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .codexExec, configured: [.gpt61SolLow, claude]), claude)
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: nil, configured: [.gpt61SolLow]), .gpt61SolLow)
    }

    func testDefaultNeverUsesArbitraryCompatibleAPIOrExpensiveTier() throws {
        let compatible = try XCTUnwrap(ClaudeCodeAIModelCatalog.compatibleBackendModelsForPicker(.glmZAI).first)
        XCTAssertNotNil(ClaudeCodeAIModelCatalog.compatibleBackendDescriptor(for: compatible))
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .claudeCode, configured: [.gpt61SolLow, compatible]), .gpt61SolLow)
        XCTAssertNil(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .claudeCode, configured: [compatible, .gpt61SolHigh]))
        XCTAssertNil(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: nil, configured: []))
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: compatible.rawValue, currentProvider: .claudeCode, configured: [compatible]), compatible, "Other API routes require an explicit choice")
    }

    func testExplicitUnavailableModelNeverSilentlyFallsBack() {
        let codex = AgentRepromptModelPolicy.preferredCodex
        XCTAssertNil(AgentRepromptModelPolicy.resolve(selection: "unknown-future-model", currentProvider: .codexExec, configured: [codex]))
        XCTAssertNil(AgentRepromptModelPolicy.resolve(selection: AIModel.gpt61SolLow.rawValue, currentProvider: .codexExec, configured: [codex]))
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: AIModel.gpt61SolLow.rawValue, currentProvider: .codexExec, configured: [codex, .gpt61SolLow]), .gpt61SolLow)
    }

    func testPillMenuSharesOneAvailabilityPassAndActionsResolveFreshPinnedDefault() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let claude = AgentRepromptModelPolicy.preferredClaude
        var checks: [AIModel: Int] = [:]
        vm.repromptAvailability = { model in
            checks[model, default: 0] += 1
            return model == claude || model == .gpt61SolLow
        }
        let menu = vm.repromptPillProps()
        XCTAssertEqual(menu.resolvedModel, claude)
        XCTAssertTrue(menu.configuredModels.contains(claude))
        XCTAssertTrue(menu.isAvailable)
        XCTAssertTrue(menu.dataDisclosure.contains { $0.contains(claude.displayName) })
        XCTAssertTrue(menu.modelSelectionRaw.isEmpty)
        XCTAssertFalse(checks.isEmpty)
        XCTAssertTrue(checks.values.allSatisfy { $0 == 1 }, "Menu resolution must reuse its filtered list")
        XCTAssertNil(vm.repromptDefaultModel, "An off menu must not pin a billing route")

        vm.repromptEnabled = true
        XCTAssertEqual(vm.repromptPillProps().resolvedModel, claude)
        XCTAssertEqual(vm.repromptDefaultModel?.model, claude)
        vm.repromptAvailability = { $0 == .gpt61SolLow }
        XCTAssertNil(vm.resolvedRepromptModel(), "Actions must not reuse the earlier menu's availability")
        let refreshed = vm.repromptPillProps()
        XCTAssertNil(refreshed.resolvedModel, "Losing a pinned route must not silently switch billing")
        XCTAssertEqual(refreshed.configuredModels, [.gpt61SolLow])
        XCTAssertFalse(refreshed.isAvailable)
        XCTAssertTrue(refreshed.dataDisclosure.isEmpty)
        vm.setRepromptModelRaw(AIModel.gpt61SolLow.rawValue)
        XCTAssertEqual(vm.repromptPillProps().modelSelectionRaw, AIModel.gpt61SolLow.rawValue)
    }

    func testPillClickRejectsChangedRecipientAndPayloadUntilRedisclosed() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let claude = AgentRepromptModelPolicy.preferredClaude
        vm.repromptAvailability = { $0 == .gpt61SolLow }
        let shown = vm.repromptPillProps()
        XCTAssertEqual(shown.resolvedModel, .gpt61SolLow)

        vm.repromptAvailability = { $0 == claude || $0 == .gpt61SolLow }
        XCTAssertFalse(vm.validateRepromptPillDisclosure(shown))
        let redisclosed = vm.ui.statusPills.snapshot.reprompt
        XCTAssertEqual(redisclosed.resolvedModel, claude)
        XCTAssertTrue(vm.validateRepromptPillDisclosure(redisclosed))
        XCTAssertNil(vm.repromptDefaultModel)

        vm.setRepromptIncludesRecentChat(!vm.repromptIncludesRecentChat)
        XCTAssertFalse(vm.validateRepromptPillDisclosure(redisclosed))
        XCTAssertTrue(vm.validateRepromptPillDisclosure(vm.ui.statusPills.snapshot.reprompt))
    }

    func testResolvedDefaultDisappearingRequiresChoiceRatherThanBillingRouteSwitch() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let claude = AgentRepromptModelPolicy.preferredClaude
        fixture.viewModel.repromptEnabled = true // Enabled Re-prompt owns a pinned billing route.
        fixture.viewModel.repromptAvailability = { [claude] in $0 == claude || $0 == .gpt61SolLow }
        XCTAssertEqual(fixture.viewModel.resolvedRepromptModel(), claude)
        fixture.viewModel.repromptAvailability = { $0 == .gpt61SolLow }
        XCTAssertNil(fixture.viewModel.resolvedRepromptModel())
        XCTAssertEqual(fixture.viewModel.repromptPillProps().modelDisplayName, "Choose a model")
        fixture.viewModel.setRepromptModelRaw(AIModel.gpt61SolLow.rawValue)
        XCTAssertEqual(fixture.viewModel.resolvedRepromptModel(), .gpt61SolLow)
    }

    func testSavedUnavailableSelectionIsExplainedAndOnlyExplicitAutomaticResetResolvesDefault() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let claude = AgentRepromptModelPolicy.preferredClaude
        fixture.viewModel.repromptAvailability = { [claude] in $0 == claude }
        fixture.viewModel.setRepromptModelRaw(AIModel.gpt61SolLow.rawValue)
        XCTAssertEqual(fixture.viewModel.repromptModelResolution(), .savedSelectionUnavailable(raw: AIModel.gpt61SolLow.rawValue))
        let props = fixture.viewModel.repromptPillProps()
        XCTAssertFalse(props.isAvailable, "A disconnected saved choice is never replaced by the connected default")
        XCTAssertTrue(props.unavailableReason?.contains("saved") == true)
        fixture.viewModel.useAutomaticRepromptModel()
        XCTAssertEqual(fixture.viewModel.repromptModelSelectionRaw(), "")
        XCTAssertEqual(fixture.viewModel.resolvedRepromptModel(), claude)
    }

    func testDisabledPillRenderDoesNotPinRouteWhileAvailabilityLoads() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let claude = AgentRepromptModelPolicy.preferredClaude
        XCTAssertFalse(fixture.viewModel.repromptEnabled)
        fixture.viewModel.repromptAvailability = { $0 == .gpt61SolLow }
        XCTAssertEqual(fixture.viewModel.repromptPillProps().modelDisplayName, AIModel.gpt61SolLow.displayName)
        XCTAssertNil(fixture.viewModel.repromptDefaultModel, "Rendering an off pill is not consent or use")
        fixture.viewModel.repromptAvailability = { [claude] in $0 == claude || $0 == .gpt61SolLow }
        XCTAssertEqual(fixture.viewModel.resolvedRepromptModel(), claude, "A late subscription replaces an unused API default")
        _ = fixture.viewModel.repromptModelResolution(pinningDefault: true)
        XCTAssertEqual(fixture.viewModel.repromptDefaultModel?.model, claude)
        fixture.viewModel.repromptAvailability = { $0 == .gpt61SolLow }
        XCTAssertEqual(fixture.viewModel.repromptModelResolution(), .automaticDefaultUnavailable(claude))
    }

    func testPillReturnWithoutModelSendsAsTypedInsteadOfStartingDoomedPreparation() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.viewModel.repromptEnabled = true
        fixture.viewModel.repromptAvailability = { _ in false }
        XCTAssertFalse(try fixture.begin(text: "Fix the parser"), "No model: ordinary Return proceeds to the normal send path")
        XCTAssertNil(fixture.viewModel.repromptOperation)
        XCTAssertNil(fixture.viewModel.repromptUIStore.presentation)
    }

    func testUnavailableReasonsDistinguishLostDefaultFromMissingDefault() {
        let claude = AgentRepromptModelPolicy.preferredClaude
        XCTAssertNil(AgentRepromptModelResolution.resolved(claude).unavailableReason)
        XCTAssertEqual(AgentRepromptModelResolution.resolved(claude).model, claude)
        let lost = AgentRepromptModelResolution.automaticDefaultUnavailable(claude).unavailableReason ?? ""
        XCTAssertTrue(lost.contains(claude.displayName) && lost.contains("billing"))
        let none = AgentRepromptModelResolution.noAutomaticDefault.unavailableReason ?? ""
        XCTAssertTrue(none.contains("Claude Code") && none.contains("Codex"))
        XCTAssertNil(AgentRepromptModelResolution.noAutomaticDefault.model)
    }

    func testDisclosureSummaryIsConciseButKeepsEssentialConsentFacts() {
        let withChat = AgentRepromptDisclosure.summary(modelName: "Sonnet Low", routeName: "Claude Code", includesRecentChat: true)
        let withoutChat = AgentRepromptDisclosure.summary(modelName: "Sonnet Low", routeName: "Claude Code", includesRecentChat: false)
        XCTAssertEqual(withChat.count, 3)
        XCTAssertEqual(withoutChat.count, 3)
        let text = withChat.joined(separator: " ")
        XCTAssertLessThanOrEqual(text.split(separator: " ").count, 70, "The consent summary must not become a wall of text")
        for fact in ["Sonnet Low", "Claude Code", "attachment names", "session title", "Never file contents", "billing", "retention", "secrets", "Auto Effort", "recent chat"] {
            XCTAssertTrue(text.contains(fact), "Missing consent fact: \(fact)")
        }
        let bare = withoutChat.joined(separator: " ")
        XCTAssertTrue(bare.contains("attachment names"))
        XCTAssertFalse(bare.contains("recent chat") || bare.contains("session title"), "Conversation exposure is disclosed only when enabled")
    }

    func testRewriterUsesLowEffortWithoutSerialDecisionOrImplementingModelMutation() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let model = AgentRepromptModelPolicy.preferredClaude
        let implementing = fixture.session.selectedModelRaw
        let low = await fixture.viewModel.chooseRepromptEffort(model: model, text: "Fix a parser edge case", requestID: UUID())
        XCTAssertEqual(low.defaultReasoningEffort, "low")
        fixture.store.setAutoEffortBackendRaw(fixture.backend.id.rawValue)
        fixture.store.setAutoEffortEnabled(true)
        await fixture.runtime.reconcileDemand()
        let chosen = await fixture.viewModel.chooseRepromptEffort(model: model, text: "Fix a parser edge case", requestID: UUID())
        let requests = await fixture.backend.requests
        XCTAssertTrue(requests.isEmpty, "A wording pass must not wait for a separate decision-backend call")
        XCTAssertEqual(chosen.providerType, model.providerType)
        XCTAssertEqual(chosen.modelName, model.modelName)
        XCTAssertEqual(chosen.defaultReasoningEffort, "low")
        XCTAssertEqual(fixture.session.selectedModelRaw, implementing)
        XCTAssertNil(fixture.session.autoEffortJudgmentID)
    }

    func testEffortVariantsNeverChangeExplicitServiceTier() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        let model = AIModel.openAIServiceTierVariant(base: .gpt61SolHigh, tier: "priority")
        let chosen = await fixture.viewModel.chooseRepromptEffort(model: model, text: "Fix parser", requestID: UUID())
        XCTAssertEqual(chosen.openAIServiceTierOverride, "priority")
        XCTAssertEqual(chosen.modelName, model.modelName)
        XCTAssertEqual(chosen.defaultReasoningEffort, "low")
    }

    func testSideCallModelsIncludeDirectRoutes() {
        XCTAssertTrue(AgentRepromptModelPolicy.supportsSideCall(.gpt61SolLow))
        XCTAssertTrue(AgentRepromptModelPolicy.supportsSideCall(AgentRepromptModelPolicy.preferredClaude))
    }

    func testOpenCodeRepromptRequiresAnExplicitConnectedSelection() {
        let model = AIModel.openCodeCustom(name: "google/gemini-test")
        let automatic = AgentRepromptModelPolicy.preferredCodex
        let selection = model.rawValue
        XCTAssertTrue(model.canStream)
        XCTAssertTrue(AgentRepromptModelPolicy.supportsSideCall(model))
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: selection, currentProvider: .codexExec, configured: [automatic, model]), model)
        XCTAssertNil(AgentRepromptModelPolicy.resolve(selection: selection, currentProvider: .codexExec, configured: [automatic]))
        XCTAssertEqual(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .codexExec, configured: [model, automatic]), automatic)
        XCTAssertNil(AgentRepromptModelPolicy.resolve(selection: nil, currentProvider: .openCode, configured: [model]))
    }

    func testPreparationSendsDraftAttachmentsAndConversationButNoManifest() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        let body = try await preparedBody(fixture)
        XCTAssertEqual(body["originalText"] as? String, "Look at this")
        let attachments = try XCTUnwrap(body["attachments"] as? [[String: String]])
        XCTAssertEqual(attachments, [["name": "shot.png", "kind": "image"], ["name": "Sources/App.swift", "kind": "taggedFile"]])
        let chat = try XCTUnwrap(body["recentChat"] as? [[String: Any]])
        XCTAssertEqual(chat.map { $0["user"] as? String }, ["first", "second"], "Every closed turn must reach the rewriter")
        XCTAssertNil(body["manifest"])
        XCTAssertEqual(fixture.viewModel.repromptUIStore.presentation?.usesChatContext, true)
    }

    func testRecentChatToggleWithholdsConversationButNotDraftAttachments() async throws {
        let fixture = try await AgentRepromptTestFixture()
        defer { fixture.cleanUp() }
        fixture.enableReprompt()
        fixture.viewModel.setRepromptIncludesRecentChat(false)
        let body = try await preparedBody(fixture)
        XCTAssertNil(body["recentChat"])
        XCTAssertNil(body["sessionTitle"])
        XCTAssertNotNil(body["attachments"])
    }

    private func preparedBody(_ fixture: AgentRepromptTestFixture) async throws -> [String: Any] {
        let items: [AgentChatItem] = [
            .init(kind: .user, text: "first", sequenceIndex: 0), .init(kind: .assistant, text: "reply one", sequenceIndex: 1),
            .init(kind: .user, text: "second", sequenceIndex: 2), .init(kind: .assistant, text: "reply two", sequenceIndex: 3)
        ]
        let session = fixture.session
        session.items = items
        session.transcript = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        session.pendingFileAttachments = [.init(source: .localFile(path: "/secret/shot.png"), fileName: "shot.png")]
        session.pendingTaggedFileAttachments = [.init(relativePath: "Sources/App.swift", displayName: "App.swift")]
        let probe = AgentRepromptStreamProbe()
        fixture.viewModel.repromptService = .init(transport: { message, _, publish in
            await probe.append(message.conversationMessages[0].content)
            try await publish(AgentRepromptServiceTests.valid)
        })
        XCTAssertTrue(try fixture.begin(text: "Look at this"))
        try await AsyncTestWait.waitUntil("completed preparation", timeout: 5) { fixture.viewModel.repromptOperation?.phase == .completed }
        let values = await probe.values
        let content = try XCTUnwrap(values.first)
        XCTAssertFalse(content.contains("secret"), "A local path must not reach the rewriter")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
    }
}
