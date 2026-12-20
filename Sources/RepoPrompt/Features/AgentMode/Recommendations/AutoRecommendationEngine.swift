import Foundation
import RepoPromptAIContracts
import RepoPromptSettingsCore

// Import AIModel for type-safe model references

// MARK: - Provider Flags Helper

/// Helper struct to expose provider status from APISettingsViewModel.
struct ProviderFlags {
    let hasOpenAIKey: Bool
    let openAIValid: Bool
    let claudeCodeConnected: Bool
    let codexConnected: Bool
    let cursorConnected: Bool
}

// MARK: - Auto Recommendation Engine

/// Core logic service that detects provider availability and computes recommendations.
/// Does NOT perform network calls - only consults existing flags and settings.
@MainActor
final class AutoRecommendationEngine {
    // MARK: - Dependencies

    private let settingsStore: GlobalSettingsStore
    private let profileSettingsManager: any AgentModelsSettingsManaging
    private(set) weak var apiSettingsViewModel: APISettingsViewModel?

    // MARK: - Constants

    /// How long before wizard completion expires (3 days).
    private let completionRecencyInterval: TimeInterval = 3 * 24 * 60 * 60

    // MARK: - Initialization

    init(
        settingsStore: GlobalSettingsStore,
        profileSettingsManager: any AgentModelsSettingsManaging,
        apiSettingsViewModel: APISettingsViewModel
    ) {
        self.settingsStore = settingsStore
        self.profileSettingsManager = profileSettingsManager
        self.apiSettingsViewModel = apiSettingsViewModel

        // Ensure schema version is up to date on init
        settingsStore.ensureLatestRecommendationSchema(currentVersion: BestPracticeProfiles.versionCode)
    }

    // MARK: - Provider Status

    /// Compute provider status snapshot without network calls.
    func computeProviderStatus() -> ProviderStatusSnapshot {
        guard let vm = apiSettingsViewModel else {
            return ProviderStatusSnapshot(
                claudeCodeCLI: .notConfigured,
                codexCLI: .notConfigured,
                cursorCLI: .notConfigured,
                grokBuildCLI: .notConfigured,
                openAI: .notConfigured
            )
        }

        return vm.recommendationProviderStatusSnapshot
    }

    /// Get provider flags from APISettingsViewModel.
    func getProviderFlags() -> ProviderFlags? {
        guard let vm = apiSettingsViewModel else { return nil }
        return ProviderFlags(
            hasOpenAIKey: !vm.openAIApiKey.isEmpty,
            openAIValid: vm.isOpenAIKeyValid,
            claudeCodeConnected: vm.isClaudeCodeConnected,
            codexConnected: vm.isCodexConnected,
            cursorConnected: vm.isCursorConnected
        )
    }

    // MARK: - Compute Recommendations

    /// Compute all recommendations for a workspace and Agent Models editing scope.
    /// Recommendation satisfaction compares against the targeted profile rather than
    /// raw global settings. Mute/completion state remains workspace-local via `workspaceID`.
    func computeRecommendations(
        for identity: AgentModelsOperationIdentity,
        enabledProviders: Set<RecommendationProviderKind> = Set(RecommendationProviderKind.allCases)
    ) -> RecommendationSet {
        let scope = identity.scope
        let actualStatus = computeProviderStatus()
        let status = actualStatus.filtered(to: enabledProviders)
        let profile = profile(for: scope)

        var result = RecommendationSet()

        // Chat Model Recommendation
        if var chatRec = computeChatModelRecommendation(status: status) {
            chatRec.alreadySatisfied = isChatModelAlreadyConfigured(chatRec, profile: profile)
            result.chatModel = chatRec
        }

        // Context Builder Recommendation
        if var cbRec = computeContextBuilderRecommendation(status: status) {
            cbRec.alreadySatisfied = isContextBuilderAlreadyConfigured(cbRec, profile: profile)
            result.contextBuilder = cbRec
        }

        // MCP Preset Exposure Recommendation
        if var mcpRec = computeMCPPresetExposureRecommendation() {
            mcpRec.alreadySatisfied = isMCPPresetExposureAlreadyConfigured(mcpRec)
            result.mcpPresetExposure = mcpRec
        }

        // MCP Agent Defaults Recommendation
        if status.hasAnyCLIAgentReady, let agentRec = computeMCPAgentDefaultsRecommendation(
            scope: scope,
            actualStatus: actualStatus,
            recommendedStatus: status
        ) {
            result.mcpAgentDefaults = agentRec
        }

        return result
    }

    // MARK: - Chat Model Recommendation

    private func computeChatModelRecommendation(status: ProviderStatusSnapshot) -> ChatModelRecommendation? {
        let bestPlanning = BestPracticeProfiles.bestPlanning
        let codexPlanningRaw = Self.preferredCodexFamilyModelRaw(
            "sol",
            effort: .high,
            fallback: .gpt61SolHigh
        )
        let codexPlanningModel = AIModel.codexCustom(name: codexPlanningRaw)
        let codexPlanningLabel = AgentModelCatalog.displayName(for: codexPlanningRaw, agentKind: .codexExec)
        let apiPlanningModel = AIModel.gpt61SolHigh
        let apiPlanningModelString = apiPlanningModel.rawValue
        let apiPlanningModelLabel = apiPlanningModel.displayName

        // Build available options
        var codexOption: ChatBackendOption?
        var openAIOption: ChatBackendOption?
        var claudeCodeOption: ChatBackendOption?

        // Codex CLI option - PREFERRED for chat
        if status.codexCLI == .ready {
            codexOption = ChatBackendOption(
                kind: .codex,
                displayName: "Codex CLI (Recommended)",
                modelString: codexPlanningModel.rawValue,
                description: "\(codexPlanningLabel) – strong reasoning with practical limits",
                tradeoffs: [
                    "• Strong reasoning without extended wait times",
                    "• Won't exhaust weekly usage limits quickly",
                    "• XHigh available for complex tasks when needed"
                ]
            )
        }

        // OpenAI API option - use the current Sol model with explicit high reasoning.
        if status.openAI == .ready {
            openAIOption = ChatBackendOption(
                kind: .openAI,
                displayName: "OpenAI API",
                modelString: apiPlanningModelString,
                description: "\(apiPlanningModelLabel) via API – use \(bestPlanning.modelLabel) through ChatGPT Pro export/planning",
                tradeoffs: [
                    "• API-backed planning and review when Codex CLI is unavailable",
                    "• Visible reasoning traces",
                    "• GPT-6.1 Sol is available through the OpenAI Responses API"
                ]
            )
        }

        // Claude Code CLI option - use Opus for chat (great at editing/context)
        if status.claudeCodeCLI == .ready {
            claudeCodeOption = ChatBackendOption(
                kind: .claudeCode,
                displayName: "Claude Code",
                modelString: AIModel.claudeCodeOpus.rawValue, // Opus for chat
                description: "\(BestPracticeProfiles.claudeCodeOpusRecommendationLabel) – great for editing and context management",
                tradeoffs: [
                    "• Excellent at file editing and code modifications",
                    "• Superior context window management",
                    "• Strong alternative to Codex for agentic tasks"
                ]
            )
        }

        let antigravityOption: ChatBackendOption? = if status.antigravityCLI == .ready,
                                                       let raw = AgentModelCatalogRuntime.shared.acpRegistry
                                                       .resolvedSnapshot(for: .antigravity)?.preferredModelRaw
        {
            ChatBackendOption(
                kind: .antigravity,
                displayName: "Google Antigravity",
                modelString: AIModel.antigravityCustom(name: raw).rawValue,
                description: AIModel.antigravityCustom(name: raw).displayName,
                tradeoffs: ["Uses the Google account signed in to agy."]
            )
        } else {
            nil
        }

        // Determine default backend and upgrade hint
        // Priority for CHAT: Codex CLI > OpenAI API > Claude Code > Google Antigravity
        let defaultBackend: ChatBackendKind
        var priorityPath: [String] = []
        var upgradeHint: String? = nil

        if codexOption != nil {
            defaultBackend = .codex
            priorityPath = ["Codex CLI (\(codexPlanningLabel))", "OpenAI API", "Claude Code"]
        } else if openAIOption != nil {
            defaultBackend = .openAI
            priorityPath = ["OpenAI API (\(apiPlanningModelLabel))", "Claude Code"]
            upgradeHint = "Connect Codex CLI for \(codexPlanningLabel) – strong reasoning with practical usage limits (requires OpenAI Plus/Pro)."
        } else if claudeCodeOption != nil {
            defaultBackend = .claudeCode
            priorityPath = ["Claude Code"]
            upgradeHint = "For best chat experience, connect Codex CLI (requires OpenAI Plus/Pro) for \(codexPlanningLabel) – balances quality with usage limits."
        } else if antigravityOption != nil {
            defaultBackend = .antigravity
            priorityPath = ["Google Antigravity"]
        } else {
            return nil
        }

        return ChatModelRecommendation(
            defaultBackend: defaultBackend,
            codexOption: codexOption,
            openAIOption: openAIOption,
            claudeCodeOption: claudeCodeOption,
            priorityPath: priorityPath,
            upgradeHint: upgradeHint,
            antigravityOption: antigravityOption
        )
    }

    // MARK: - Free Tier Chat Model Recommendation

    /// Compute chat model recommendation for CE users.
    /// Priority: Claude Code > Codex CLI > OpenAI API
    private func computeFreeTierChatModelRecommendation(status: ProviderStatusSnapshot) -> ChatModelRecommendation? {
        var claudeCodeOption: ChatBackendOption?
        var codexOption: ChatBackendOption?
        var openAIOption: ChatBackendOption?

        // Priority 1: Claude Code CLI
        if status.claudeCodeCLI == .ready {
            claudeCodeOption = ChatBackendOption(
                kind: .claudeCode,
                displayName: "Claude Code CLI (Recommended)",
                modelString: AIModel.claudeCodeSonnet.rawValue,
                description: "Claude Sonnet via Claude Code CLI",
                tradeoffs: [
                    "• Excellent chat and editing capabilities",
                    "• Good balance of speed and quality",
                    "• Uses your Claude Code subscription"
                ]
            )
        }

        // Priority 2: Codex CLI
        if status.codexCLI == .ready {
            let modelRaw = Self.preferredCodexFamilyModelRaw("sol", effort: .medium, fallback: .gpt61SolMedium)
            codexOption = ChatBackendOption(
                kind: .codex,
                displayName: "Codex CLI",
                modelString: AIModel.codexCustom(name: modelRaw).rawValue,
                description: "\(AgentModelCatalog.displayName(for: modelRaw, agentKind: .codexExec)) via Codex CLI",
                tradeoffs: [
                    "• Superior reasoning capabilities",
                    "• Excellent for complex tasks",
                    "• Uses your Codex subscription"
                ]
            )
        }

        // Priority 4: OpenAI API
        if status.openAI == .ready {
            openAIOption = ChatBackendOption(
                kind: .openAI,
                displayName: "OpenAI API",
                modelString: AIModel.gpt61Sol.rawValue,
                description: "GPT-6.1 Sol via OpenAI API",
                tradeoffs: [
                    "• Superior reasoning capabilities",
                    "• Pay-per-use pricing",
                    "• Direct API access"
                ]
            )
        }

        // Determine default backend based on priority
        let defaultBackend: ChatBackendKind
        var priorityPath: [String] = []

        if claudeCodeOption != nil {
            defaultBackend = .claudeCode
            priorityPath.append("Claude Code CLI")
        } else if codexOption != nil {
            defaultBackend = .codex
            priorityPath.append("Codex CLI")
        } else if openAIOption != nil {
            defaultBackend = .openAI
            priorityPath.append("OpenAI API")
        } else {
            // No suitable providers available
            return nil
        }

        return ChatModelRecommendation(
            defaultBackend: defaultBackend,
            codexOption: codexOption,
            openAIOption: openAIOption,
            claudeCodeOption: claudeCodeOption,
            priorityPath: priorityPath,
            upgradeHint: nil
        )
    }

    private static func preferredCodexFamilyModelRaw(
        _ family: String,
        effort: CodexReasoningEffort,
        fallback: AgentModel
    ) -> String {
        AgentModelCatalog.preferredCodexFamilyModelRaw(family, effort: effort) ?? fallback.rawValue
    }

    // MARK: - Context Builder Recommendation

    private func computeContextBuilderRecommendation(
        status: ProviderStatusSnapshot
    ) -> ContextBuilderRecommendation? {
        Self.contextBuilderRecommendation(status: status)
    }

    /// Shared Context Builder recommendation ranking used by both the wizard and startup restore.
    /// Keeping this pure prevents startup fallback behavior from drifting from the recommendation UI.
    static func contextBuilderRecommendation(
        status: ProviderStatusSnapshot
    ) -> ContextBuilderRecommendation? {
        // Priority: Codex CLI (requires CLI) > Claude Code > Cursor CLI
        // Cursor is a fallback only; it does not take priority over existing recommended providers.
        // Note: codexExec agent requires Codex CLI specifically, not just OpenAI API key
        if status.codexCLI == .ready {
            let modelRaw = preferredCodexFamilyModelRaw("luna", effort: .low, fallback: .gpt6LunaLow)
            let model = AgentModel.resolvedModel(forRaw: modelRaw, agentKind: .codexExec) ?? .gpt6LunaLow
            return ContextBuilderRecommendation(
                recommendedAgent: .codexExec,
                recommendedModel: model,
                rationale: BestPracticeProfiles.contextBuilderRationale
            )
        } else if status.claudeCodeCLI == .ready {
            return ContextBuilderRecommendation(
                recommendedAgent: .claudeCode,
                recommendedModel: .claudeSonnet,
                rationale: "Claude Code with Sonnet provides strong context building with good balance of speed and quality.",
                upgradeHint: "For best context building, connect Codex CLI with GPT-6 Luna Low. Requires OpenAI Plus/Pro subscription."
            )
        } else if status.cursorCLI == .ready {
            return ContextBuilderRecommendation(
                recommendedAgent: .cursor,
                recommendedModel: .cursorComposer2,
                rationale: "Cursor CLI with Composer 2 can handle context building when the preferred Codex or Claude Code providers are not configured.",
                upgradeHint: "For best context building, connect Codex CLI with GPT-6 Luna Low or Claude Code with Sonnet."
            )
        }

        return nil
    }

    /// Restores a usable saved Context Builder agent, using its catalog default when the saved model is absent or blank.
    /// Invalid nonempty models or unavailable agents fall back through the same recommendation ranking as the wizard.
    static func resolveContextBuilderSelection(
        persistedAgentRaw: String?,
        persistedModelRaw: String?,
        availability: AgentModelCatalog.AvailabilityContext,
        enabledRecommendationProviders: Set<RecommendationProviderKind> = Set(RecommendationProviderKind.allCases)
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        if let agentRaw = persistedAgentRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
           let agent = AgentProviderKind(rawValue: agentRaw),
           contextBuilderSavedSelectionIssue(agentRaw: agentRaw, modelRaw: persistedModelRaw, availability: availability) == nil
        {
            return AgentModelCatalog.normalizeSelection(
                agentRaw: agent.rawValue,
                modelRaw: persistedModelRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
                availability: availability,
                surface: .contextBuilder
            )
        }

        let status = ProviderStatusSnapshot(
            claudeCodeCLI: availability.claudeCodeAvailable ? .ready : .notConfigured,
            codexCLI: availability.codexAvailable ? .ready : .notConfigured,
            cursorCLI: availability.cursorAvailable ? .ready : .notConfigured,
            grokBuildCLI: availability.grokBuildAvailable ? .ready : .notConfigured,
            openAI: .notConfigured
        ).filtered(to: enabledRecommendationProviders)
        if let recommendation = contextBuilderRecommendation(status: status) {
            return AgentModelCatalog.normalizeSelection(
                agentRaw: recommendation.recommendedAgent.rawValue,
                modelRaw: recommendation.recommendedModel.rawValue,
                availability: availability,
                surface: .contextBuilder
            )
        }

        guard let availableAgent = AgentModelCatalog.selectableAgents(
            availability: availability,
            surface: .contextBuilder
        ).first(where: {
            switch $0 {
            case .claudeCode:
                enabledRecommendationProviders.contains(.claudeCode)
            case .codexExec:
                enabledRecommendationProviders.contains(.codex)
            case .cursor:
                enabledRecommendationProviders.contains(.cursor)
            case .grokBuild:
                enabledRecommendationProviders.contains(.grokBuild)
            case .openCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
                true
            case .antigravity, .devin:
                false
            }
        }) else {
            return nil
        }
        return AgentModelCatalog.normalizeSelection(
            agentRaw: availableAgent.rawValue,
            modelRaw: nil,
            availability: availability
        )
    }

    static func contextBuilderSavedSelectionIssue(
        agentRaw: String?,
        modelRaw: String?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> String? {
        guard let raw = agentRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard let agent = AgentProviderKind(rawValue: raw) else { return "Unknown provider: \(raw)." }
        switch AgentModelCatalog.AgentSelectionSurface.contextBuilder.eligibility(for: agent, availability: availability) {
        case .unsupportedOperation:
            return "\(agent.displayName) does not support Context Builder discovery."
        case .unavailableModel:
            return "\(agent.displayName) is not connected."
        case .eligible:
            let model = modelRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return model.isEmpty || isValidPersistedContextBuilderModel(model, for: agent, availability: availability)
                ? nil : "The saved \(agent.displayName) model (\(model)) is unavailable."
        }
    }

    private static func isValidPersistedContextBuilderModel(
        _ rawModel: String,
        for agent: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> Bool {
        if agent == .openCode,
           rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
           .caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        {
            return true
        }
        return AgentModelCatalog.isValid(rawModel: rawModel, for: agent, availability: availability, surface: .contextBuilder)
    }

    // MARK: - MCP Preset Exposure Recommendation

    private func computeMCPPresetExposureRecommendation() -> MCPPresetExposureRecommendation? {
        let showModelPresets = settingsStore.mcpShowModelPresets()
        let temporarilyDisabled = settingsStore.mcpTemporarilyDisablePresets()

        // If presets toggle is OFF, recommend enabling it (and we'll set temp disable too)
        if !showModelPresets {
            return MCPPresetExposureRecommendation(
                shouldTemporarilyDisablePresets: false, // false = recommend enabling the whole feature
                rationale: "Enable MCP model presets to use the recommended MCP chat model."
            )
        }

        // If presets are ON but temp disable is OFF, recommend enabling temp disable
        // This shows the MCP chat model dropdown directly instead of presets
        if !temporarilyDisabled {
            return MCPPresetExposureRecommendation(
                shouldTemporarilyDisablePresets: true, // true = recommend showing MCP chat model dropdown
                rationale: "Use the MCP chat model dropdown directly for better control over model selection."
            )
        }

        // Both settings are correctly configured - no recommendation needed
        return nil
    }

    // MARK: - MCP Agent Defaults Recommendation

    /// Keep CLI readiness/filtering separate from providers whose availability is runtime-owned.
    func mcpAgentAvailabilityContext(
        from status: ProviderStatusSnapshot,
        runtimeAvailability: AgentModelCatalog.AvailabilityContext
    ) -> AgentModelCatalog.AvailabilityContext {
        let backendStore = ClaudeCodeCompatibleBackendStore.shared
        return AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: status.claudeCodeCLI == .ready,
            codexAvailable: status.codexCLI == .ready,
            openCodeAvailable: false,
            cursorAvailable: status.cursorCLI == .ready,
            grokBuildAvailable: status.grokBuildCLI == .ready,
            antigravityAvailable: runtimeAvailability.antigravityAvailable,
            devinAvailable: runtimeAvailability.devinAvailable,
            zaiConfigured: backendStore.isConfigured(.glmZAI) && backendStore.config(for: .glmZAI).isEnabled && backendStore.config(for: .glmZAI).isValid,
            kimiConfigured: backendStore.isConfigured(.kimi) && backendStore.config(for: .kimi).isEnabled && backendStore.config(for: .kimi).isValid,
            customClaudeCompatibleConfigured: backendStore.isConfigured(.custom) && backendStore.config(for: .custom).isEnabled && backendStore.config(for: .custom).isValid
        )
    }

    private func computeMCPAgentDefaultsRecommendation(
        scope: AgentModelsEditingScope,
        actualStatus: ProviderStatusSnapshot,
        recommendedStatus: ProviderStatusSnapshot
    ) -> MCPAgentDefaultsRecommendation? {
        let runtimeAvailability = apiSettingsViewModel?.agentModeAvailabilityContext ?? .none
        let availability = mcpAgentAvailabilityContext(from: actualStatus, runtimeAvailability: runtimeAvailability)
        let recommendedAvailability = mcpAgentAvailabilityContext(from: recommendedStatus, runtimeAvailability: runtimeAvailability)
        let profileStore = AgentModelsProfileRoleDefaultsStore(
            overrides: profile(for: scope).mcpAgentRoleOverrides
        )
        let resolutions = MCPAgentRoleDefaultsService.resolutions(
            availability: availability,
            recommendedAvailability: recommendedAvailability,
            settingsStore: profileStore
        )
        guard !resolutions.isEmpty else { return nil }

        let currentDefaults = resolutions.map { res -> MCPAgentRoleDefault in
            let model = AgentModel.resolvedModel(forRaw: res.effective.modelRaw, agentKind: res.effective.agent)
                ?? AgentModel(rawValue: res.effective.modelRaw) ?? .defaultModel
            return MCPAgentRoleDefault(
                role: res.role,
                roleLabel: res.roleLabel,
                roleDescription: res.roleDescription,
                agent: res.effective.agent,
                model: model,
                modelDisplayName: res.effectiveDisplayName,
                selectionIDRaw: res.selectionID.rawValue
            )
        }

        let recommendedDefaults = resolutions.map { res -> MCPAgentRoleDefault in
            let model = AgentModel.resolvedModel(forRaw: res.recommended.modelRaw, agentKind: res.recommended.agent)
                ?? AgentModel(rawValue: res.recommended.modelRaw) ?? .defaultModel
            let selID = AgentModelSelectionID(agentRaw: res.recommended.agent.rawValue, modelRaw: res.recommended.modelRaw)
            return MCPAgentRoleDefault(
                role: res.role,
                roleLabel: res.roleLabel,
                roleDescription: res.roleDescription,
                agent: res.recommended.agent,
                model: model,
                modelDisplayName: res.recommendedDisplayName,
                selectionIDRaw: selID.rawValue
            )
        }

        let alreadySatisfied = zip(currentDefaults, recommendedDefaults).allSatisfy {
            $0.selectionIDRaw == $1.selectionIDRaw
        }

        // Suggest upgrade if only some CLIs are available
        let upgradeHint: String? = {
            if recommendedStatus.codexCLI != .ready {
                return "Connect Codex CLI for GPT-6 Luna Low (explore/discovery), GPT-6.1 Sol Medium (engineer and design fallback), and GPT-6.1 Sol High (pair/Oracle)."
            }
            if recommendedStatus.claudeCodeCLI != .ready {
                return "Connect Claude Code for Claude Opus (design/pair). Best for architecture and creative work."
            }
            return nil
        }()

        var rec = MCPAgentDefaultsRecommendation(
            currentRoleDefaults: currentDefaults,
            recommendedRoleDefaults: recommendedDefaults,
            upgradeHint: upgradeHint
        )
        rec.alreadySatisfied = alreadySatisfied
        return rec
    }

    /// Apply MCP agent defaults by clearing overrides in the targeted Agent Models scope.
    func applyMCPAgentDefaultsRecommendation(
        _: MCPAgentDefaultsRecommendation,
        identity: AgentModelsOperationIdentity
    ) {
        updateProfile(
            scope: identity.scope,
            contextBuilderWriteIntent: .preserveExistingOwnership
        ) { profile in
            profile.mcpAgentRoleOverrides = nil
        }
    }

    // MARK: - Apply Recommendations

    /// Returns equivalent Codex model IDs for a recommended model raw string.
    /// Example: gpt-5.2-codex-medium -> gpt-5.2-codex.
    private func codexEquivalentModelCandidates(for rawModel: String) -> [String] {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var candidates: [String] = []
        var seen = Set<String>()
        func appendUnique(_ value: String) {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { return }
            let key = normalized.lowercased()
            guard seen.insert(key).inserted else { return }
            candidates.append(normalized)
        }

        appendUnique(trimmed)
        let specifier = CodexModelSpecifier(raw: trimmed)
        if let base = specifier.baseModel {
            appendUnique(base)
            if specifier.reasoningEffort == nil {
                for effort in CodexReasoningEffort.displayOrder {
                    appendUnique("\(base)-\(effort.rawValue)")
                }
            }
        }
        return candidates
    }

    /// Keeps recommendations hardcoded while resolving to an equivalent Codex dynamic model
    /// when model/list data is available.
    private func resolveContextBuilderRecommendedModelRaw(_ rec: ContextBuilderRecommendation) -> String {
        let fallback = rec.recommendedModel.rawValue
        guard rec.recommendedAgent == .codexExec else { return fallback }

        let options = CodexDynamicModelStore.modelOptions()
        guard !options.isEmpty else { return fallback }

        var dynamicIDByLower: [String: String] = [:]
        for option in options {
            let id = option.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let key = id.lowercased()
            if dynamicIDByLower[key] == nil {
                dynamicIDByLower[key] = id
            }
        }

        let fallbackSpecifier = CodexModelSpecifier(raw: fallback)
        for candidate in codexEquivalentModelCandidates(for: fallback) {
            guard let matched = dynamicIDByLower[candidate.lowercased()] else { continue }
            let matchedSpecifier = CodexModelSpecifier(raw: matched)
            // Preserve the recommended effort if it is explicit. Some app-server lists expose
            // base IDs only (for example `gpt-5.3-codex`), which otherwise degrades UI mapping.
            if fallbackSpecifier.reasoningEffort != nil, matchedSpecifier.reasoningEffort == nil {
                continue
            }
            return matched
        }

        return fallback
    }

    /// Resolve the chat model raw value a recommendation should apply.
    func recommendedChatModelRaw(_ rec: ChatModelRecommendation, backend: ChatBackendKind) -> String? {
        // Determine the model string based on backend choice.
        // For CLI-driven backends (Claude Code), we use a reasonable default model.
        let modelString: String = switch backend {
        case .claudeCode:
            rec.claudeCodeOption?.modelString ?? AIModel.claudeCodeOpus.rawValue
        case .codex:
            rec.codexOption?.modelString ?? AIModel.codexCustom(
                name: Self.preferredCodexFamilyModelRaw("sol", effort: .high, fallback: .gpt61SolHigh)
            ).rawValue
        case .openAI:
            rec.openAIOption?.modelString
                ?? AIModel.gpt61SolHigh.rawValue
        case .antigravity:
            rec.antigravityOption?.modelString
                ?? ""
        }
        let trimmedModel = modelString.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedModel.isEmpty ? nil : trimmedModel
    }

    /// Resolve the Context Builder model raw value a recommendation should apply.
    func recommendedContextBuilderModelRaw(_ rec: ContextBuilderRecommendation) -> String {
        resolveContextBuilderRecommendedModelRaw(rec)
    }

    /// Apply chat model recommendation for a workspace.
    /// Configures both built-in chat model and MCP planning model in the target profile.
    func applyChatModelRecommendation(
        _ rec: ChatModelRecommendation,
        backend: ChatBackendKind,
        identity: AgentModelsOperationIdentity
    ) {
        guard let trimmedModel = recommendedChatModelRaw(rec, backend: backend) else { return }

        updateProfile(
            scope: identity.scope,
            contextBuilderWriteIntent: .preserveExistingOwnership
        ) { profile in
            profile.planningModelRaw = trimmedModel
            profile.preferredComposeModelRaw = trimmedModel
        }
    }

    /// Apply context builder recommendation in the target Agent Models profile.
    func applyContextBuilderRecommendation(
        _ rec: ContextBuilderRecommendation,
        identity: AgentModelsOperationIdentity,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent = .userInitiated
    ) {
        let resolvedModelRaw = recommendedContextBuilderModelRaw(rec)

        updateProfile(
            scope: identity.scope,
            contextBuilderWriteIntent: contextBuilderWriteIntent
        ) { profile in
            profile.contextBuilderAgentRaw = rec.recommendedAgent.rawValue
            profile = profile.replacingContextBuilderModel(resolvedModelRaw, for: rec.recommendedAgent.rawValue)
        }
    }

    /// Apply every model-family recommendation in one pass.
    ///
    /// Composes `applyChatModelRecommendation` + `applyContextBuilderRecommendation`
    /// + `applyMCPAgentDefaultsRecommendation` (and optionally `applyMCPPresetExposure`),
    /// then posts `.recommendationsDidApply` for each unique affected scope so listeners refresh. Intended for the
    /// "Apply Recommended Setup" button on the Agent Models settings page; callers
    /// that want row-level control should keep using the individual apply methods.
    ///
    /// SEARCH-HELPER: Agent Models, Apply Recommended Setup, bulk apply
    func applyModelRecommendations(
        _ rec: RecommendationSet,
        identity: AgentModelsOperationIdentity,
        includePresetExposure: Bool = false
    ) {
        if let chat = rec.chatModel {
            applyChatModelRecommendation(chat, backend: chat.defaultBackend, identity: identity)
        }
        if let cb = rec.contextBuilder {
            applyContextBuilderRecommendation(cb, identity: identity)
        }
        if let agentDefaults = rec.mcpAgentDefaults {
            applyMCPAgentDefaultsRecommendation(agentDefaults, identity: identity)
        }
        if includePresetExposure, let presetExposure = rec.mcpPresetExposure {
            applyMCPPresetExposure(presetExposure)
        }

        RecommendationApplyNotification.post(
            sourceWorkspaceID: identity.sourceWorkspaceID,
            agentModelsScope: rec.hasAgentModelsRecommendations ? identity.scope : nil,
            includesPresetExposure: includePresetExposure && rec.mcpPresetExposure != nil
        )
    }

    /// Apply MCP preset exposure recommendation.
    func applyMCPPresetExposure(_ rec: MCPPresetExposureRecommendation) {
        if rec.shouldTemporarilyDisablePresets {
            // Temporarily disable presets
            settingsStore.setMCPTemporarilyDisablePresets(true)
        } else {
            // Enable the preset feature section (turn on the main toggle)
            settingsStore.setMCPShowModelPresets(true)
            // Temporarily disable presets to show the MCP chat model dropdown directly
            // This guides users to use the recommended MCP chat model instead of arbitrary chat models
            settingsStore.setMCPTemporarilyDisablePresets(true)
        }

        // Note: Notification is posted by the caller (wizard) after all recommendations are applied
    }

    // MARK: - Scoped Profile Helpers

    private func profile(for scope: AgentModelsEditingScope) -> AgentModelsSettingsProfile {
        switch scope {
        case .global:
            profileSettingsManager.globalAgentModelsProfile()
        case let .workspace(workspaceID):
            profileSettingsManager.workspaceAgentModelsProfile(for: workspaceID)
                ?? profileSettingsManager.effectiveAgentModelsProfile(workspaceID: workspaceID)
        }
    }

    private func updateProfile(
        scope: AgentModelsEditingScope,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent,
        _ mutation: (inout AgentModelsSettingsProfile) -> Void
    ) {
        var profile = profile(for: scope)
        mutation(&profile)
        switch scope {
        case .global:
            profileSettingsManager.setGlobalAgentModelsProfile(
                profile,
                contextBuilderWriteIntent: contextBuilderWriteIntent
            )
        case let .workspace(workspaceID):
            profileSettingsManager.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile)
        }
    }

    // MARK: - Auto-Apply for New Workspaces

    /// Auto-applies recommended defaults when global settings are not yet configured.
    /// Since Context Builder agent/model are now GLOBAL (not per-workspace), this checks global settings.
    /// Returns true if any mutations were applied.
    @discardableResult
    func autoApplyRecommendationsIfEligible(for workspaceID: UUID) -> Bool {
        // Check GLOBAL settings for whether user has already configured Context Builder agent
        // If global is already configured, don't auto-apply
        if settingsStore.hasUserSetGlobalContextBuilderAgentDefaults {
            return false
        }

        // Compute recommendations
        let identity = AgentModelsOperationIdentity(sourceWorkspaceID: workspaceID, scope: .global)
        let recs = computeRecommendations(for: identity)
        var didApply = false

        // Apply Context Builder recommendation if global not already configured
        if let cbRec = recs.contextBuilder,
           !cbRec.alreadySatisfied
        {
            applyContextBuilderRecommendation(
                cbRec,
                identity: identity,
                contextBuilderWriteIntent: .automaticSeed
            )
            didApply = true
        }

        return didApply
    }

    // MARK: - Mute Management

    /// Check if a recommendation is muted for this workspace.
    func isMuted(_ kind: RecommendationKind, workspaceID: UUID) -> Bool {
        let settings = settingsStore.chatSettings(for: workspaceID)
        return settings.mutedRecommendationIDs?.contains(kind.rawValue) ?? false
    }

    /// Mute a recommendation for this workspace.
    func mute(_ kind: RecommendationKind, workspaceID: UUID) {
        var settings = settingsStore.chatSettings(for: workspaceID)
        var set = settings.mutedRecommendationIDs ?? []
        set.insert(kind.rawValue)
        settings.mutedRecommendationIDs = set
        settingsStore.updateChatSettings(settings, commit: true)
    }

    /// Unmute a recommendation for this workspace.
    func unmute(_ kind: RecommendationKind, workspaceID: UUID) {
        var settings = settingsStore.chatSettings(for: workspaceID)
        settings.mutedRecommendationIDs?.remove(kind.rawValue)
        settingsStore.updateChatSettings(settings, commit: true)
    }

    /// Clear wizard dismissals and recent-completion state for this workspace.
    func resetWizardState(workspaceID: UUID) {
        var settings = settingsStore.chatSettings(for: workspaceID)
        settings.mutedRecommendationIDs = nil
        settings.lastRecommendationWizardCompletedAt = nil
        settingsStore.updateChatSettings(settings, commit: true)
    }

    // MARK: - Completion Tracking

    /// Check if wizard was completed recently for this workspace.
    func hasCompletedRecently(workspaceID: UUID) -> Bool {
        let settings = settingsStore.chatSettings(for: workspaceID)
        guard let last = settings.lastRecommendationWizardCompletedAt else { return false }
        return Date().timeIntervalSince(last) < completionRecencyInterval
    }

    /// Mark wizard as completed for this workspace.
    func markWizardCompleted(workspaceID: UUID) {
        var settings = settingsStore.chatSettings(for: workspaceID)
        settings.lastRecommendationWizardCompletedAt = Date()
        settingsStore.updateChatSettings(settings, commit: true)
    }

    /// Filter out muted recommendations from a set.
    /// Mark muted recommendations with their isMuted flag (instead of filtering them out).
    func applyMutedFlags(_ set: RecommendationSet, workspaceID: UUID) -> RecommendationSet {
        var result = set

        if isMuted(.chatModel, workspaceID: workspaceID) {
            result.chatModel?.isMuted = true
        }
        if isMuted(.contextBuilderAgent, workspaceID: workspaceID) {
            result.contextBuilder?.isMuted = true
        }
        if isMuted(.mcpPresetExposure, workspaceID: workspaceID) {
            result.mcpPresetExposure?.isMuted = true
        }
        if isMuted(.mcpAgentDefaults, workspaceID: workspaceID) {
            result.mcpAgentDefaults?.isMuted = true
        }

        return result
    }

    // MARK: - Satisfaction Checks

    private struct CodexChatModelIdentity {
        let baseModel: String
        let effort: CodexReasoningEffort
    }

    private func codexChatModelIdentity(for rawValue: String) -> CodexChatModelIdentity? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let model = AIModel.fromModelName(trimmed), model.providerType == .codex else {
            return nil
        }

        let modelSpecifier = CodexModelSpecifier(raw: model.modelName)
        let rawSpecifier = CodexModelSpecifier(raw: trimmed)
        let unprefixedRawSpecifier: CodexModelSpecifier? = trimmed.hasPrefix("codex_cli_")
            ? CodexModelSpecifier(raw: String(trimmed.dropFirst("codex_cli_".count)))
            : nil
        guard let baseModel = (modelSpecifier.baseModel ?? rawSpecifier.baseModel ?? unprefixedRawSpecifier?.baseModel)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !baseModel.isEmpty
        else {
            return nil
        }
        guard let effort = CodexReasoningEffort.parse(model.defaultReasoningEffort)
            ?? rawSpecifier.reasoningEffort
            ?? unprefixedRawSpecifier?.reasoningEffort
            ?? modelSpecifier.reasoningEffort
        else {
            return nil
        }
        return CodexChatModelIdentity(baseModel: baseModel.lowercased(), effort: effort)
    }

    private func effortRank(_ effort: CodexReasoningEffort) -> Int {
        CodexReasoningEffort.displayOrder.firstIndex(of: effort) ?? 0
    }

    private func chatModelSelection(_ currentRaw: String, satisfiesRecommended recommendedRaw: String) -> Bool {
        let current = currentRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let recommended = recommendedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty, !recommended.isEmpty else { return false }
        if current.caseInsensitiveCompare(recommended) == .orderedSame {
            return true
        }
        guard let currentCodex = codexChatModelIdentity(for: current),
              let recommendedCodex = codexChatModelIdentity(for: recommended),
              currentCodex.baseModel == recommendedCodex.baseModel
        else {
            return false
        }
        return effortRank(currentCodex.effort) >= effortRank(recommendedCodex.effort)
    }

    /// Check if chat model is already configured to match the current default recommendation.
    /// Lower-priority available backends do not satisfy this check, so newly connected
    /// higher-priority providers surface as recommendation upgrades.
    /// Checks both preferredComposeModel (UI chat) and planningModel (MCP default)
    /// from the active Agent Models profile.
    private func isChatModelAlreadyConfigured(
        _ rec: ChatModelRecommendation,
        profile: AgentModelsSettingsProfile
    ) -> Bool {
        guard let recommendedModel = rec.option(for: rec.defaultBackend)?.modelString,
              !recommendedModel.isEmpty
        else {
            return false
        }

        let currentPlanning = profile.planningModelRaw ?? ""
        let currentCompose = profile.syncChatModelWithOracle
            ? currentPlanning
            : (profile.preferredComposeModelRaw ?? "")

        return chatModelSelection(currentCompose, satisfiesRecommended: recommendedModel)
            && chatModelSelection(currentPlanning, satisfiesRecommended: recommendedModel)
    }

    /// Infer which chat backend is currently configured based on the stored model string.
    /// Returns nil if the current model doesn't match any of the available options.
    /// Prefers planningModel (MCP default) over preferredComposeModel for inference.
    func inferCurrentChatBackend(
        from rec: ChatModelRecommendation,
        scope: AgentModelsEditingScope = .global
    ) -> ChatBackendKind? {
        let profile = profile(for: scope)
        let currentModel = profile.planningModelRaw ?? profile.preferredComposeModelRaw

        guard let current = currentModel, !current.isEmpty else { return nil }

        return rec.availableOptions.first(where: { option in
            guard let modelString = option.modelString else { return false }
            return chatModelSelection(current, satisfiesRecommended: modelString)
        })?.kind
    }

    /// Check if context builder is already configured to match the recommendation
    /// in the active Agent Models profile.
    private func isContextBuilderAlreadyConfigured(
        _ rec: ContextBuilderRecommendation,
        profile: AgentModelsSettingsProfile
    ) -> Bool {
        let agentRaw = profile.contextBuilderAgentRaw
        let modelRaw = agentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] }
        let agentMatch = agentRaw == rec.recommendedAgent.rawValue
        let modelMatch: Bool = {
            guard let modelRaw else { return false }
            if rec.recommendedAgent != .codexExec {
                return modelRaw == rec.recommendedModel.rawValue
            }

            let normalized = modelRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { return false }

            var accepted = Set(codexEquivalentModelCandidates(for: rec.recommendedModel.rawValue).map { $0.lowercased() })
            accepted.insert(resolveContextBuilderRecommendedModelRaw(rec).lowercased())
            return accepted.contains(normalized)
        }()
        return agentMatch && modelMatch
    }

    /// Check if MCP preset exposure is already configured to match the recommendation.
    private func isMCPPresetExposureAlreadyConfigured(_ rec: MCPPresetExposureRecommendation) -> Bool {
        let showModelPresets = settingsStore.mcpShowModelPresets()
        let temporarilyDisabled = settingsStore.mcpTemporarilyDisablePresets()

        // If recommendation is to enable the whole feature (shouldTemporarilyDisablePresets = false),
        // check if both showModelPresets AND temporarilyDisabled are true
        // (we enable presets but show MCP chat model dropdown directly)
        if !rec.shouldTemporarilyDisablePresets {
            return showModelPresets && temporarilyDisabled
        }

        // If recommendation is to just enable temp disable (shouldTemporarilyDisablePresets = true),
        // presets toggle is already on, just check if temp disable is on
        return temporarilyDisabled
    }
}
