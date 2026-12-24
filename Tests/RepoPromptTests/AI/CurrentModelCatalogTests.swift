import Combine
import Foundation
import Observation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
@testable import RepoPromptHTTPProviders
import RepoPromptSecureStorage
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

/// Built-in chat and Agent Mode catalog identities and provider mappings.
final class CurrentModelCatalogTests: XCTestCase {
    // MARK: Codex CLI (chat)

    func testCodexCLIGPT6EntriesRoundTripWithExpectedEfforts() {
        let expectations: [(AIModel, String, String, String)] = [
            (.codexCliGpt61SolLow, "codex_cli_gpt-6.1-sol-low", "gpt-6.1-sol", "low"),
            (.codexCliGpt61SolMedium, "codex_cli_gpt-6.1-sol-medium", "gpt-6.1-sol", "medium"),
            (.codexCliGpt61SolHigh, "codex_cli_gpt-6.1-sol-high", "gpt-6.1-sol", "high"),
            (.codexCliGpt61SolXHigh, "codex_cli_gpt-6.1-sol-xhigh", "gpt-6.1-sol", "xhigh"),
            (.codexCliGpt61SolMax, "codex_cli_gpt-6.1-sol-max", "gpt-6.1-sol", "max"),
            (.codexCliGpt61SolUltra, "codex_cli_gpt-6.1-sol-ultra", "gpt-6.1-sol", "ultra"),
            (.codexCliGpt6AstraLow, "codex_cli_gpt-6-astra-low", "gpt-6-astra", "low"),
            (.codexCliGpt6AstraMax, "codex_cli_gpt-6-astra-max", "gpt-6-astra", "max"),
            (.codexCliGpt6LunaLow, "codex_cli_gpt-6-luna-low", "gpt-6-luna", "low"),
            (.codexCliGpt6LunaMax, "codex_cli_gpt-6-luna-max", "gpt-6-luna", "max"),
            (.codexCliGpt6SolMedium, "codex_cli_gpt-6-sol-medium", "gpt-6-sol", "medium"),
            (.codexCliGpt6SolMax, "codex_cli_gpt-6-sol-max", "gpt-6-sol", "max")
        ]
        let codexModels = AIModel.modelsForProvider(.codex)
        for (model, raw, base, effort) in expectations {
            XCTAssertEqual(model.rawValue, raw)
            XCTAssertEqual(AIModel.fromModelName(raw), model, raw)
            XCTAssertEqual(model.modelName, base, raw)
            XCTAssertEqual(model.defaultReasoningEffort, effort, raw)
            XCTAssertEqual(model.providerType, .codex, raw)
            XCTAssertTrue(model.displayName.hasPrefix("CLI·GPT-6"), raw)
            if CodexDynamicModelStore.load().isEmpty {
                XCTAssertTrue(codexModels.contains(model), raw)
            }
        }
    }

    func testCodexSpecifierDecodesGPT6ExtendedEffortsWithoutDiscovery() {
        let solUltra = CodexModelSpecifier(raw: "gpt-6.1-sol-ultra", discoveredRecords: [])
        XCTAssertEqual(solUltra.baseModel, "gpt-6.1-sol")
        XCTAssertEqual(solUltra.reasoningEffort, .ultra)

        let astraMax = CodexModelSpecifier(raw: "gpt-6-astra-max", discoveredRecords: [])
        XCTAssertEqual(astraMax.baseModel, "gpt-6-astra")
        XCTAssertEqual(astraMax.reasoningEffort, .max)

        // Astra is not advertised with Ultra; an unknown suffix stays part of the base ID.
        XCTAssertNil(CodexModelSpecifier(raw: "gpt-6-astra-ultra", discoveredRecords: []).reasoningEffort)
    }

    // MARK: Codex Agent Mode

    func testAgentModeCodexCatalogListsGPT6FamilyAndResolvesSelections() {
        let codexModels = AgentModel.modelsForAgent(.codexExec)
        for model: AgentModel in [
            .gpt61SolLow, .gpt61SolMedium, .gpt61SolHigh, .gpt61SolXHigh, .gpt61SolMax, .gpt61SolUltra,
            .gpt6AstraLow, .gpt6AstraMedium, .gpt6AstraHigh, .gpt6AstraXHigh, .gpt6AstraMax,
            .gpt6LunaLow, .gpt6LunaMax, .gpt6SolLow, .gpt6SolMax
        ] {
            XCTAssertTrue(codexModels.contains(model), model.rawValue)
            XCTAssertEqual(model.contextWindowTokens, 1_050_000, model.rawValue)
            XCTAssertTrue(model.isExtendedContext, model.rawValue)
        }
        XCTAssertEqual(AgentModel.resolvedModel(forRaw: "gpt-6.1-sol-high", agentKind: .codexExec), .gpt61SolHigh)
        XCTAssertEqual(AgentModel.resolvedModel(forRaw: "gpt-6.1-sol", agentKind: .codexExec), .gpt61SolMedium)
        XCTAssertEqual(AgentModel.resolvedModel(forRaw: "gpt-6-astra-max", agentKind: .codexExec), .gpt6AstraMax)
        XCTAssertEqual(AgentModel.gpt61SolHigh.discoveryTags, [.complex, .engineering, .pair, .extendedContext])
    }

    func testNewestSolFamilyIsGPT61AmongStaticCodexOptions() throws {
        let options = AgentModel.modelsForAgent(.codexExec).map {
            AgentModelOption(rawValue: $0.rawValue, displayName: $0.displayName, description: nil, isDefault: false)
        }
        let sol = try XCTUnwrap(AgentModelCatalog.preferredCodexFamilyOption("sol", from: options))
        XCTAssertEqual(CodexModelSpecifier(raw: sol.rawValue, discoveredRecords: []).baseModel, "gpt-6.1-sol")
        let luna = try XCTUnwrap(AgentModelCatalog.preferredCodexFamilyOption("luna", from: options))
        XCTAssertEqual(CodexModelSpecifier(raw: luna.rawValue, discoveredRecords: []).baseModel, "gpt-6-luna")
    }

    // MARK: Direct OpenAI API

    func testDirectOpenAIGPT6EntriesUseResponsesAPIWithEfforts() {
        let expectations: [(AIModel, String, String, String)] = [
            (.gpt63Astra, "gpt-6.3-astra", "gpt-6.3-astra", "medium"),
            (.gpt63AstraLow, "gpt-6.3-astra-low", "gpt-6.3-astra", "low"),
            (.gpt63AstraHigh, "gpt-6.3-astra-high", "gpt-6.3-astra", "high"),
            (.gpt63AstraXHigh, "gpt-6.3-astra-xhigh", "gpt-6.3-astra", "xhigh"),
            (.gpt63AstraMax, "gpt-6.3-astra-max", "gpt-6.3-astra", "max"),
            (.gpt62Sol, "gpt-6.2-sol", "gpt-6.2-sol", "medium"),
            (.gpt62SolLow, "gpt-6.2-sol-low", "gpt-6.2-sol", "low"),
            (.gpt62SolHigh, "gpt-6.2-sol-high", "gpt-6.2-sol", "high"),
            (.gpt62SolXHigh, "gpt-6.2-sol-xhigh", "gpt-6.2-sol", "xhigh"),
            (.gpt62SolMax, "gpt-6.2-sol-max", "gpt-6.2-sol", "max"),
            (.gpt62Astra, "gpt-6.2-astra", "gpt-6.2-astra", "medium"),
            (.gpt62AstraLow, "gpt-6.2-astra-low", "gpt-6.2-astra", "low"),
            (.gpt62AstraHigh, "gpt-6.2-astra-high", "gpt-6.2-astra", "high"),
            (.gpt62AstraXHigh, "gpt-6.2-astra-xhigh", "gpt-6.2-astra", "xhigh"),
            (.gpt62AstraMax, "gpt-6.2-astra-max", "gpt-6.2-astra", "max"),
            (.gpt61Sol, "gpt-6.1-sol", "gpt-6.1-sol", "medium"),
            (.gpt61SolLow, "gpt-6.1-sol-low", "gpt-6.1-sol", "low"),
            (.gpt61SolHigh, "gpt-6.1-sol-high", "gpt-6.1-sol", "high"),
            (.gpt61SolXHigh, "gpt-6.1-sol-xhigh", "gpt-6.1-sol", "xhigh"),
            (.gpt61SolMax, "gpt-6.1-sol-max", "gpt-6.1-sol", "max"),
            (.gpt61Terra, "gpt-6.1-terra", "gpt-6.1-terra", "medium"),
            (.gpt61TerraNone, "gpt-6.1-terra-none", "gpt-6.1-terra", "none"),
            (.gpt61TerraLow, "gpt-6.1-terra-low", "gpt-6.1-terra", "low"),
            (.gpt61TerraHigh, "gpt-6.1-terra-high", "gpt-6.1-terra", "high"),
            (.gpt61TerraXHigh, "gpt-6.1-terra-xhigh", "gpt-6.1-terra", "xhigh"),
            (.gpt61TerraMax, "gpt-6.1-terra-max", "gpt-6.1-terra", "max"),
            (.gpt6Astra, "gpt-6-astra", "gpt-6-astra", "medium"),
            (.gpt6AstraMax, "gpt-6-astra-max", "gpt-6-astra", "max"),
            (.gpt6Luna, "gpt-6-luna", "gpt-6-luna", "medium"),
            (.gpt6LunaLow, "gpt-6-luna-low", "gpt-6-luna", "low"),
            (.gpt6Sol, "gpt-6-sol", "gpt-6-sol", "medium")
        ]
        let openAIModels = AIModel.modelsForProvider(.openAI)
        for (model, raw, apiName, effort) in expectations {
            XCTAssertEqual(model.rawValue, raw)
            XCTAssertEqual(AIModel.fromModelName(raw), model, raw)
            XCTAssertEqual(model.modelName, apiName, raw)
            XCTAssertEqual(model.providerType, .openAI, raw)
            XCTAssertTrue(model.usesResponsesAPI, raw)
            XCTAssertEqual(model.defaultReasoningEffort, effort, raw)
            XCTAssertTrue(openAIModels.contains(model), raw)
        }
    }

    // MARK: Direct Anthropic API

    func testDirectAnthropicClaude5EntriesAreAdaptiveThinkingOnly() {
        let expectations: [(AIModel, String)] = [
            (.claudeSonnet55, "claude-sonnet-5-5"),
            (.claudeSonnet5, "claude-sonnet-5"),
            (.claudeOpus55, "claude-opus-5-5"),
            (.claudeOpus5, "claude-opus-5"),
            (.claudeFable52, "claude-fable-5-2"),
            (.claudeFable51, "claude-fable-5-1"),
            (.claudeMythos51, "claude-mythos-5-1")
        ]
        let anthropicModels = AIModel.modelsForProvider(.anthropic)
        for (model, raw) in expectations {
            XCTAssertEqual(model.rawValue, raw)
            XCTAssertEqual(AIModel.fromModelName(raw), model, raw)
            XCTAssertEqual(model.modelName, raw)
            XCTAssertEqual(model.providerType, .anthropic, raw)
            XCTAssertTrue(anthropicModels.contains(model), raw)
            XCTAssertTrue(AnthropicProvider.usesAdaptiveThinkingOnly(model.modelName), raw)
        }
        XCTAssertTrue(AIModel.claudeMythos51.displayName.contains("Restricted"))
        // Pre-5.x models keep the legacy budget_tokens / temperature request shape.
        for legacy in ["claude-opus-4-6", "claude-sonnet-4-5-20250929", "claude-haiku-4-5", "claude-sonnet-4-5-20250929-thinking"] {
            XCTAssertFalse(AnthropicProvider.usesAdaptiveThinkingOnly(legacy), legacy)
        }
    }

    // MARK: OpenRouter

    func testOpenRouterPresetsUseDottedVersionSlugs() {
        let expectations: [(AIModel, String)] = [
            (.openrouterGpt61Sol, "openai/gpt-6.1-sol"),
            (.openrouterGpt6Astra, "openai/gpt-6-astra"),
            (.openrouterGpt6Luna, "openai/gpt-6-luna"),
            (.openrouterClaudeSonnet55, "anthropic/claude-sonnet-5.5"),
            (.openrouterClaudeOpus55, "anthropic/claude-opus-5.5"),
            (.openrouterClaudeFable52, "anthropic/claude-fable-5.2"),
            (.openrouterClaudeFable51, "anthropic/claude-fable-5.1")
        ]
        let openRouterModels = AIModel.modelsForProvider(.openRouter)
        for (model, slug) in expectations {
            XCTAssertEqual(model.rawValue, slug)
            XCTAssertEqual(model.modelName, slug)
            XCTAssertEqual(AIModel.fromModelName(slug), model, slug)
            XCTAssertEqual(model.providerType, .openRouter, slug)
            XCTAssertTrue(openRouterModels.contains(model), slug)
        }
    }

    func testFable52CatalogsPreservePinnedSelectionsAndEfforts() throws {
        for model: AIModel in [.claudeFable52, .claudeFable51, .openrouterClaudeFable52, .openrouterClaudeFable51] {
            XCTAssertEqual(AIModel.fromModelName(model.rawValue), model)
        }
        XCTAssertEqual(AIModel.claudeFable52.displayName, "Claude Fable 5.2")
        let agents = AgentModel.modelsForAgent(.claudeCode)
        XCTAssertTrue(agents.contains(.claudeFable52))
        XCTAssertTrue(agents.contains(.claudeFable51))
        XCTAssertEqual(AgentModel.claudeFable52.contextWindowTokens, 1_000_000)
        XCTAssertEqual(AgentModel.resolvedModel(forRaw: "claude-fable-5-2", agentKind: .claudeCode), .claudeFable52)
        for effort in ["low", "medium", "high", "xhigh", "max"] {
            let specifier = "claude-fable-5-2:\(effort)"
            let model = try XCTUnwrap(ClaudeCodeAIModelCatalog.validatedModel(specifier: specifier))
            XCTAssertEqual(ClaudeCodeAIModelCatalog.runtimeSpecifierRaw(for: model), specifier)
        }
    }

    func testClaudeCodePickerListsOpus56BetweenOpusLatestAndOpus55() throws {
        let picker = ClaudeCodeAIModelCatalog.modelsForPicker()
        let opusLatest = try XCTUnwrap(picker.firstIndex(of: .claudeCodeOpus))
        let opus56 = try XCTUnwrap(picker.firstIndex(of: .claudeCodeModel(specifier: "claude-opus-5-6")))
        let opus55 = try XCTUnwrap(picker.firstIndex(of: .claudeCodeModel(specifier: "claude-opus-5-5")))
        XCTAssertLessThan(opusLatest, opus56)
        XCTAssertLessThan(opus56, opus55)

        let specifiers = ["claude-opus-5-6"] + ["low", "medium", "high", "xhigh", "max"].map { "claude-opus-5-6:\($0)" }
        XCTAssertEqual(picker[opus56 ..< opus55].compactMap { ClaudeCodeAIModelCatalog.runtimeSpecifierRaw(for: $0) }, specifiers)
        for model in picker[opus56 ..< opus55] {
            XCTAssertEqual(AIModel.fromModelName(model.rawValue), model, model.rawValue)
        }
        XCTAssertEqual(ClaudeCodeAIModelCatalog.displayName(for: "claude-opus-5-6:high"), "Claude Code Opus 5.6 High")
        XCTAssertEqual(ClaudeCodeAIModelCatalog.runtimeSpecifierRaw(for: .claudeCodeOpus), "opus")
    }

    // MARK: Defaults

    func testPriorityListsPromoteGPT61SolAheadOfGPT56Sol() throws {
        for list in [AIModel.simpleDiffPriority, AIModel.mediumDiffPriority, AIModel.highDiffPriority] {
            let gpt61 = try XCTUnwrap(list.firstIndex { $0.modelName == "gpt-6.1-sol" && $0.providerType == .codex })
            let gpt56 = try XCTUnwrap(list.firstIndex { $0.modelName == "gpt-5.6-sol" && $0.providerType == .codex })
            XCTAssertLessThan(gpt61, gpt56)
            let sonnet55 = try XCTUnwrap(list.firstIndex(of: .claudeSonnet55))
            let sonnet45 = try XCTUnwrap(list.firstIndex(of: .claude4Sonnet))
            XCTAssertLessThan(sonnet55, sonnet45)
            XCTAssertFalse(list.contains(.claudeMythos51))
        }
        XCTAssertEqual(BestPracticeProfiles.bestInAppPlanningReview.agentModel, .gpt61SolHigh)
        XCTAssertEqual(BestPracticeProfiles.bestPlanning.modelString, "gpt-6.1-sol")
    }
}

final class OpenAIProModeTests: XCTestCase {
    private let variants: [(AIModel, String)] = [
        (.gpt6AstraProLow, "low"),
        (.gpt6AstraPro, "medium"),
        (.gpt6AstraProHigh, "high"),
        (.gpt6AstraProXHigh, "xhigh"),
        (.gpt6AstraProMax, "max")
    ]

    func testProSelectionsRoundTripWithoutChangingTheAPIModelIdentity() {
        let catalog = AIModel.modelsForProvider(.openAI)
        for (model, effort) in variants {
            XCTAssertTrue(catalog.contains(model))
            XCTAssertEqual(AIModel.fromModelName(model.rawValue), model)
            XCTAssertEqual(model.modelName, "gpt-6-astra")
            XCTAssertEqual(model.providerType, .openAI)
            XCTAssertTrue(model.usesResponsesAPI)
            XCTAssertFalse(model.canStream)
            XCTAssertEqual(model.openAIReasoningMode, "pro")
            XCTAssertEqual(model.defaultReasoningEffort, effort)
            XCTAssertNotEqual(model, AIModel.gpt6Astra)
            XCTAssertTrue(model.displayName.contains("Astra Pro"))
        }
        for model: AIModel in [.gpt6Astra, .gpt6AstraMax, .gpt61Sol, .gpt54Pro, .codexCliGpt6AstraMax] {
            XCTAssertNil(model.openAIReasoningMode, model.rawValue)
        }
    }

    func testProAliasesAreExcludedFromAutomaticAzureOfferingsWithoutDroppingExplicitSelections() throws {
        let azureModelNames = Set(AIModel.modelsForProvider(.azure).map(\.modelName))
        let defaultIDs = Set(AzureOpenAIProvider.defaultModelDescriptors.map(\.id))
        XCTAssertTrue(azureModelNames.contains(AIModel.gpt6Astra.rawValue))
        XCTAssertTrue(defaultIDs.contains(AIModel.gpt6Astra.rawValue))

        let explicit = variants.map { model, _ in
            AzureOpenAIConfiguration.ModelDescriptor(
                id: model.rawValue, displayName: "My deployment", endpoint: .responses,
                supportsStreaming: false, baseModelID: model.rawValue,
                supportsChatCompletions: false, supportsResponses: true
            )
        }
        let merged = AzureOpenAIProvider.mergedWithDefaultDescriptors(explicit)
        for (model, _) in variants {
            XCTAssertFalse(azureModelNames.contains(model.rawValue), model.rawValue)
            XCTAssertFalse(defaultIDs.contains(model.rawValue), model.rawValue)

            let retained = try XCTUnwrap(merged.first { $0.id == model.rawValue })
            XCTAssertEqual(retained.baseModelID, model.rawValue)
            XCTAssertEqual(retained.endpoint, .responses)
            XCTAssertEqual(retained.supportsStreaming, false)

            let storedSelection = AIModel.azureCustom(name: model.rawValue).rawValue
            XCTAssertEqual(AIModel.fromModelName(storedSelection)?.rawValue, storedSelection)
        }
    }

    func testForegroundAndBackgroundRequestsPreserveEffortAndOtherSDKFields() throws {
        let provider = OpenAIProvider(host: OpenAIProviderAppHost(), apiKey: "test-key", configuredMaxTokens: 4096)
        let message = AIMessage(systemPrompt: "Review carefully", userMessage: "Find defects")
        for (model, effort) in variants {
            for stream in [false, true] {
                let parameters = try provider.buildForegroundResponseParameters(message, model: model, maxTokens: 4096, stream: stream)
                let request = try provider.buildProResponseRequest(parameters, model: model)
                let body = try json(request)
                let reasoning = try XCTUnwrap(body["reasoning"] as? [String: Any])
                XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                XCTAssertEqual(body["model"] as? String, "gpt-6-astra")
                XCTAssertEqual(reasoning["mode"] as? String, "pro")
                XCTAssertEqual(reasoning["effort"] as? String, effort)
                XCTAssertEqual(reasoning["summary"] as? String, stream ? "auto" : nil)
                XCTAssertEqual(body["stream"] as? Bool, stream)
                XCTAssertEqual(body["instructions"] as? String, "Review carefully")
                XCTAssertEqual(body["max_output_tokens"] as? Int, 4096)
                XCTAssertNotNil(body["input"])
                XCTAssertNil(body["temperature"])
            }
            let parameters = try provider.buildBackgroundResponseParameters(message, model: model, maxTokens: 4096)
            let body = try json(provider.buildProResponseRequest(parameters, model: model))
            XCTAssertEqual(body["background"] as? Bool, true)
            XCTAssertEqual(body["stream"] as? Bool, false)
            XCTAssertEqual((body["reasoning"] as? [String: Any])?["mode"] as? String, "pro")
            XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, effort)
        }
    }

    func testProModePreservesExplicitServiceTierAndCustomEndpoint() throws {
        let model = AIModel.openAIServiceTierVariant(base: .gpt6AstraProMax, tier: "flex")
        XCTAssertFalse(model.canStream)
        let provider = OpenAIProvider(host: OpenAIProviderAppHost(), apiKey: "test-key", baseURL: URL(string: "https://example.test/proxy"), overrideVersion: "v4")
        let parameters = try provider.buildForegroundResponseParameters(AIMessage(systemPrompt: "", userMessage: "review"), model: model, maxTokens: nil, stream: false)
        let request = try provider.buildProResponseRequest(parameters, model: model)
        let body = try json(request)
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/proxy/v4/responses")
        XCTAssertEqual(body["service_tier"] as? String, "flex")
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["mode"] as? String, "pro")
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "max")
        XCTAssertNil(body["max_output_tokens"])
    }

    func testStandardRequestRemainsUnchangedAndCannotUseProAdapter() throws {
        let provider = OpenAIProvider(host: OpenAIProviderAppHost(), apiKey: "test-key")
        let parameters = try provider.buildForegroundResponseParameters(AIMessage(systemPrompt: "", userMessage: "review"), model: .gpt6AstraMax, maxTokens: nil, stream: true)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as? [String: Any])
        XCTAssertNil((body["reasoning"] as? [String: Any])?["mode"])
        XCTAssertThrowsError(try provider.buildProResponseRequest(parameters, model: .gpt6AstraMax))
    }

    private func json(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }
}

/// Every test binds its own store and defaults suite, so the user's stored list is never read or written.
@MainActor
final class ClaudeDiscoveredModelTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    /// Follows Claude Code's `ModelInfo` schema: aliases carry the concrete model in `resolvedModel`.
    private static let modelsJSON = """
    [
      {"value": "default", "resolvedModel": "claude-opus-5-6[1m]", "displayName": "Default (recommended)", "description": "Opus 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
      {"value": "opus", "resolvedModel": "claude-opus-5-6", "displayName": "Opus", "description": "Opus 5.6",
       "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"], "supportsFastMode": true},
      {"value": "opus[1m]", "resolvedModel": "claude-opus-5-6[1m]", "displayName": "Opus (1M context)", "description": "Opus 5.6"},
      {"value": "haiku", "resolvedModel": "claude-haiku-4-5-20251001", "displayName": "Haiku", "description": "Haiku 4.5"},
      {"value": "claude-opus-5-7", "displayName": "Opus 5.7", "description": "Next Opus",
       "supportsEffort": true, "supportedEffortLevels": ["high", "low", "turbo", 3]},
      {"value": "fable", "resolvedModel": "claude-fable-6", "displayName": "Fable", "description": "Next Fable"},
      {"value": "claude-opus-5-5", "displayName": "Opus 5.5", "description": "Already built in"},
      {"value": "claude-opus-5-9", "displayName": "Opus 5.9", "description": "Not selectable", "disabled": true},
      {"value": "glm-5.1", "displayName": "GLM 5.1", "description": "Not a Claude model"},
      {"value": 7, "displayName": "Bad value"},
      {"displayName": "No value"},
      "not an object",
      null
    ]
    """

    private let availability = AgentModelCatalog.AvailabilityContext(
        claudeCodeAvailable: true, codexAvailable: false, openCodeAvailable: false
    )

    override func setUp() async throws {
        suiteName = "ClaudeDiscoveredModelTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        // Catalog reads refresh the shared admission index; drop anything recorded from a test store.
        AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
    }

    /// Clears the shared suite first, so a list stored earlier in the same test cannot leak in.
    private func emptyStore() -> ClaudeDiscoveredModelStore {
        defaults.removePersistentDomain(forName: suiteName)
        return ClaudeDiscoveredModelStore(defaults: defaults)
    }

    private func populatedStore() -> ClaudeDiscoveredModelStore {
        let store = emptyStore()
        store.accept(modelsJSON: Self.modelsJSON)
        return store
    }

    private func bind<T>(_ store: ClaudeDiscoveredModelStore, _ body: () throws -> T) rethrows -> T {
        try ClaudeDiscoveredModelStore.currentStore.withValue(store, operation: body)
    }

    // MARK: Decoding

    func testDecodingKeepsUsableRowsAndSkipsTheRest() throws {
        let models = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: Self.modelsJSON))
        XCTAssertEqual(models.entries, [
            .init(id: "claude-opus-5-7", displayName: "Opus 5.7", description: "Next Opus", efforts: [.low, .high]),
            .init(id: "claude-fable-6", displayName: "Fable 6", description: "Next Fable", efforts: [])
        ])
        XCTAssertEqual(models.aliasVersions, ["opus": "5.6", "opus[1m]": "5.6", "haiku": "4.5", "fable": "6"])
    }

    func testAliasResolvingOutsideItsFamilyGetsNoVersion() throws {
        let models = try XCTUnwrap(ClaudeDiscoveredModels(modelsJSON: #"[{"value": "opus", "resolvedModel": "claude-sonnet-5-5"}]"#))
        XCTAssertTrue(models.aliasVersions.isEmpty)
    }

    // MARK: Persistence

    func testLastGoodListSurvivesRelaunchAndUnusableLists() {
        XCTAssertEqual(emptyStore().models, ClaudeDiscoveredModels())
        XCTAssertTrue((defaults.persistentDomain(forName: suiteName) ?? [:]).isEmpty, "Reading must not write")

        let store = populatedStore()
        let expected = store.models
        XCTAssertFalse(expected.entries.isEmpty)
        for unusable in ["", "{}", "[]", "not json", #"[{"value": "opus", "displayName": "Opus"}]"#] {
            store.accept(modelsJSON: unusable)
            XCTAssertEqual(store.models, expected, unusable)
        }
        let relaunched = ClaudeDiscoveredModelStore(defaults: defaults)
        XCTAssertEqual(relaunched.models, expected, "A new process restores the stored list")
    }

    // MARK: Pickers

    func testAgentPickerAppendsUnknownModelsAndLeavesBuiltInRowsInPlace() {
        for variants in [true, false] {
            let options = { AgentModelCatalog.options(for: .claudeCode, availability: self.availability, includeClaudeEffortVariants: variants) }
            let builtIn = bind(emptyStore(), options)
            let merged = bind(populatedStore(), options)
            XCTAssertEqual(Array(merged.prefix(builtIn.count)).map(\.rawValue), builtIn.map(\.rawValue))
            XCTAssertEqual(
                merged.dropFirst(builtIn.count).map(\.rawValue),
                variants ? ["claude-opus-5-7:low", "claude-opus-5-7:high", "claude-fable-6"] : ["claude-opus-5-7", "claude-fable-6"]
            )
            for (before, after) in zip(builtIn, merged) where before.displayName != after.displayName {
                XCTAssertTrue(before.displayName.contains("Latest"), before.displayName)
                XCTAssertEqual(before.description, after.description)
            }
        }
    }

    func testAgentMenuOffersOnlyTheEffortsClaudeCodeListed() throws {
        try bind(populatedStore()) {
            let menu = AgentModelCatalog.claudeMenu(
                for: AgentModelCatalog.options(for: .claudeCode, availability: availability), agentKind: .claudeCode
            )
            let opus = try XCTUnwrap(menu.groups.first { $0.baseModelRaw == "claude-opus-5-7" })
            XCTAssertEqual(opus.displayName, "Opus 5.7")
            XCTAssertEqual(opus.options.map(\.rawValue), ["claude-opus-5-7:low", "claude-opus-5-7:high"])
            let fable = try XCTUnwrap(menu.groups.first { $0.baseModelRaw == "claude-fable-6" })
            XCTAssertEqual(fable.options.map(\.rawValue), ["claude-fable-6"])
            XCTAssertFalse(fable.rendersAsSubmenu)
        }
    }

    func testOraclePickerAppendsUnknownModelsAndTheirRawValuesRoundTrip() throws {
        let builtIn = bind(emptyStore()) { ClaudeCodeAIModelCatalog.modelsForPicker() }
        try bind(populatedStore()) {
            let merged = ClaudeCodeAIModelCatalog.modelsForPicker()
            XCTAssertEqual(Array(merged.prefix(builtIn.count)), builtIn)
            let added = Array(merged.dropFirst(builtIn.count))
            XCTAssertEqual(
                added.compactMap(ClaudeCodeAIModelCatalog.runtimeSpecifierRaw(for:)),
                ["claude-opus-5-7", "claude-opus-5-7:low", "claude-opus-5-7:high", "claude-fable-6"]
            )
            for model in added {
                XCTAssertEqual(AIModel.fromModelName(model.rawValue), model, model.rawValue)
            }
            let groups = ClaudeCodeAIModelCatalog.menu(for: merged).groups
            XCTAssertEqual(groups.suffix(2).map(\.displayName), ["Fable 6", "Opus 5.7"])
            let opus = try XCTUnwrap(groups.last)
            XCTAssertEqual(opus.options.map(\.displayName), ["Low", "High"])
        }
    }

    func testLatestAliasShowsItsVersionAndKeepsItsWireID() throws {
        XCTAssertEqual(
            bind(emptyStore()) { AgentModelCatalog.displayName(for: "opus:high", agentKind: .claudeCode, availability: availability) },
            "Opus Latest High"
        )
        try bind(populatedStore()) {
            let options = AgentModelCatalog.options(for: .claudeCode, availability: availability)
            XCTAssertEqual(options.first { $0.rawValue == "opus:high" }?.displayName, "Opus Latest (5.6) High")
            XCTAssertEqual(options.first { $0.rawValue == "claude-opus-5-6:high" }?.displayName, "Opus 5.6 High")
            XCTAssertEqual(
                AgentModelCatalog.displayName(for: "opus:high", agentKind: .claudeCode, availability: availability),
                "Opus Latest (5.6) High"
            )

            let groups = ClaudeCodeAIModelCatalog.menu(for: ClaudeCodeAIModelCatalog.modelsForPicker()).groups
            let opus = try XCTUnwrap(groups.first { $0.baseModelRaw == "opus" })
            XCTAssertEqual(opus.displayName, "Opus Latest (5.6)")
            XCTAssertEqual(opus.options.first?.model.rawValue, "claude_code__opus:low")
            XCTAssertEqual(ClaudeCodeAIModelCatalog.runtimeSpecifierRaw(for: .claudeCodeOpus), "opus")
            XCTAssertEqual(AIModel.claudeCodeOpus.displayName, "Claude Code Opus Latest (5.6)")
            XCTAssertEqual(AIModel.claudeCodeHaiku.displayName, "Claude Code Haiku Latest (4.5)")
            XCTAssertEqual(AIModel.claudeCodeHaiku.rawValue, "haiku")
        }
    }

    func testChangedListRefreshesLabelReadersAndTheSettingsModelList() async {
        let store = emptyStore()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = bind(store) {
            APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys),
                keyManager: keys,
                loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { false },
                antigravityCLIInstalledProvider: { false },
                devinRuntimeInstalledProvider: { false }
            )
        }
        defer { api.prepareForWindowClose() }

        let rebuilt = expectation(description: "The settings model list gains the discovered model")
        rebuilt.assertForOverFulfill = false
        let subscription = api.events.availableModelsChanges.sink { models in
            if models.contains(.claudeCodeModel(specifier: "claude-opus-5-7")) { rebuilt.fulfill() }
        }
        defer { subscription.cancel() }

        // `opus` keeps its identity and only gains a version, so the model list alone cannot announce it.
        let relabeled = expectation(description: "A reader of the alias label is notified")
        bind(store) {
            api.isClaudeCodeConnected = true
            withObservationTracking {
                XCTAssertEqual(
                    AgentModelCatalog.displayName(for: "opus:high", agentKind: .claudeCode, availability: availability),
                    "Opus Latest High"
                )
            } onChange: {
                relabeled.fulfill()
            }
            store.accept(modelsJSON: Self.modelsJSON)
        }
        await fulfillment(of: [relabeled, rebuilt], timeout: 5)
    }

    // MARK: Guards

    func testOnlyNativeClaudeSessionsFeedTheCatalog() {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Discovery tests must not start a Codex session") }
        )
        let status = NativeAgentRuntimeRuntimeInitStatus(
            sessionID: nil, tools: [], mcpServerStatuses: [:],
            initializeResponse: NativeAgentRuntimeRuntimeInitStatus.InitializeResponseSnapshot(
                commands: [], agents: [], outputStyle: nil, availableOutputStyles: [], account: nil, pid: nil,
                modelsJSON: Self.modelsJSON, fastModeStateJSON: nil
            )
        )
        let store = emptyStore()
        bind(store) {
            for agent in [AgentProviderKind.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
                let session = AgentTabSession(tabID: UUID())
                session.selectedAgent = agent
                viewModel.claudeCoordinator.observeRuntimeInit(status, session: session)
                XCTAssertEqual(store.models, ClaudeDiscoveredModels(), agent.rawValue)
            }
            let native = AgentTabSession(tabID: UUID())
            native.selectedAgent = .claudeCode
            viewModel.claudeCoordinator.observeRuntimeInit(status, session: native)
            XCTAssertEqual(store.models.entries.map(\.id), ["claude-opus-5-7", "claude-fable-6"])
        }
    }

    func testOlderRuntimeStatusCannotReplaceNewerDiscovery() {
        let store = emptyStore()
        let first = ContinuousClock.now
        let other = #"[{"value":"opus","resolvedModel":"claude-opus-5-7"}]"#
        store.accept(modelsJSON: Self.modelsJSON, reportedAt: first)
        store.accept(modelsJSON: other, reportedAt: first.advanced(by: .seconds(1)))
        store.accept(modelsJSON: Self.modelsJSON, reportedAt: first)
        XCTAssertEqual(store.models.aliasVersions["opus"], "5.7")
        store.accept(modelsJSON: other, reportedAt: first.advanced(by: .seconds(3)))
        store.accept(modelsJSON: Self.modelsJSON, reportedAt: first.advanced(by: .seconds(2)))
        XCTAssertEqual(ClaudeDiscoveredModelStore(defaults: defaults).models.aliasVersions["opus"], "5.7")
    }

    func testNoEffortModelDoesNotInheritAnEffortAtLaunch() async throws {
        try await ClaudeDiscoveredModelStore.currentStore.withValue(populatedStore()) {
            let config = ClaudeCodeAgentConfig.agentMode(modelString: "claude-fable-6", effortLevel: .high)
            XCTAssertNil(config.effortLevel)
            let cli = try ClaudeCLIAppModelPolicy.resolveModelSelection(.claudeCodeModel(specifier: "claude-fable-6:high"))
            XCTAssertNil(cli.effortLevel)
            XCTAssertTrue(cli.suppressesEffortSettings)
            let resolver = ClaudeCodeLaunchEnvironmentResolver(zaiKeyProvider: { nil })
            let native = try await resolver.resolve(variant: .standard, requestedModel: "claude-fable-6")
            XCTAssertTrue(native.suppressesEffortSettings)
            XCTAssertTrue(native.removedEnvironmentKeys.contains("CLAUDE_CODE_EFFORT_LEVEL"))
            let opus = try await resolver.resolve(variant: .standard, requestedModel: "claude-opus-5-7")
            XCTAssertFalse(opus.suppressesEffortSettings)
            XCTAssertFalse(opus.removedEnvironmentKeys.contains("CLAUDE_CODE_EFFORT_LEVEL"))

            #if DEBUG
                let controller = ClaudeNativeProcessSessionController(
                    host: ClaudeNativeSessionAppHost(), runID: UUID(), tabID: UUID(), windowID: 1,
                    workspacePath: nil, config: .discovery(commandName: "/usr/bin/false")
                )
                let request = try await controller.test_resolveApplyFlagSettingsRequest(model: "claude-fable-6", effortLevel: .high)
                let settings = try XCTUnwrap(request?["settings"] as? [String: Any])
                XCTAssertEqual(settings["model"] as? String, "claude-fable-6")
                XCTAssertNil(settings["effortLevel"])
                let supported = try await controller.test_resolveApplyFlagSettingsRequest(model: "claude-opus-5-7", effortLevel: .low)
                XCTAssertEqual((supported?["settings"] as? [String: Any])?["effortLevel"] as? String, "low")
                await controller.shutdown()
            #endif
        }
    }

    func testDiscoveryNeverReachesCompatibleBackendCatalogs() {
        let context = AgentModelCatalog.AvailabilityContext(
            zaiConfigured: true, kimiConfigured: true, customClaudeCompatibleConfigured: true
        )
        for agent in [AgentProviderKind.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
            let options = { AgentModelCatalog.options(for: agent, availability: context) }
            XCTAssertEqual(bind(populatedStore(), options), bind(emptyStore(), options), agent.rawValue)
        }
    }

    func testDiscoveryChangesNoDefaultRoleOrRoutedModel() throws {
        func choices() throws -> [String] {
            let roles = AgentModelCatalog.taskLabels.map {
                AgentModelCatalog.resolveTaskLabelKind($0.kind, availability: availability)?.modelRaw ?? "none"
            }
            let routed = try AgentTaskRoutingCandidateBuilder()
                .build(allowedProviders: [.claudeCode], availability: availability)
                .map(\.target.modelRaw)
            return [
                AgentModelCatalog.defaultModelRaw(for: .claudeCode, availability: availability),
                AgentModelCatalog.normalizeSelection(agentRaw: "claudeCode", modelRaw: nil, availability: availability).modelRaw,
                AgentModelCatalog.normalizeSelection(agentRaw: "claudeCode", modelRaw: "not-a-model", availability: availability).modelRaw
            ] + roles + routed
        }
        let before = try bind(emptyStore()) { try choices() }
        XCTAssertEqual(before.first, "opus")
        XCTAssertEqual(try bind(populatedStore()) { try choices() }, before)
        bind(populatedStore()) {
            XCTAssertFalse(AgentModelCatalog.options(for: .claudeCode, availability: availability).contains(where: \.isProviderDefault))
        }
    }

    func testSavedDiscoveredModelRestoresWithoutTheStoredList() {
        bind(emptyStore()) {
            for raw in ["claude-opus-5-7", "claude-opus-5-7:high", "claude-opus-5-7:xhigh"] {
                let restored = AgentModelCatalog.normalizePersistedSelection(agentRaw: "claudeCode", modelRaw: raw, availability: .none)
                XCTAssertEqual(restored.modelRaw, raw)
                XCTAssertTrue(AgentModelCatalog.isValid(rawModel: raw, for: .claudeCode, availability: availability), raw)
                let oracleRaw = "claude_code__\(raw)"
                XCTAssertEqual(AIModel.fromModelName(oracleRaw)?.rawValue, oracleRaw)
            }
            XCTAssertEqual(
                AgentModelCatalog.displayName(for: "claude-opus-5-7:high", agentKind: .claudeCode, availability: availability),
                "Opus 5.7 High"
            )
            XCTAssertEqual(ClaudeCodeAIModelCatalog.displayName(for: "claude-opus-5-7"), "Claude Code Opus 5.7")
            XCTAssertFalse(AgentModelCatalog.isValid(rawModel: "gpt-9", for: .claudeCode, availability: availability))
        }
    }

    func testSavedEffortSurvivesAListThatNoLongerOffersIt() {
        bind(populatedStore()) {
            XCTAssertTrue(AgentModelCatalog.isValid(rawModel: "claude-opus-5-7:xhigh", for: .claudeCode, availability: availability))
        }
    }

    func testExplicitMCPRequestStillNeedsAListedModel() throws {
        let modelID = "claudeCode:claude-opus-5-7:high"
        XCTAssertThrowsError(try bind(emptyStore()) {
            try AgentMCPSelectionResolver.resolve(modelID: modelID, availability: availability)
        })
        try bind(populatedStore()) {
            XCTAssertEqual(try AgentMCPSelectionResolver.resolve(modelID: modelID, availability: availability).modelRaw, "claude-opus-5-7:high")
            for invalid in ["claudeCode:claude-opus-5-7:xhigh", "claudeCode:claude-fable-6:high"] {
                XCTAssertThrowsError(try AgentMCPSelectionResolver.resolve(modelID: invalid, availability: availability))
            }
            let bare = try AgentMCPSelectionResolver.resolve(modelID: "claudeCode:claude-fable-6", availability: availability)
            XCTAssertEqual(bare.modelRaw, "claude-fable-6")
        }
    }
}
