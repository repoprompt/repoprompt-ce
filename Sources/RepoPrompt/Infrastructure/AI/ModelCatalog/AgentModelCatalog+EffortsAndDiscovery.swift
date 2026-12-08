import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptSettingsCore

extension AgentModelCatalog {
    @discardableResult
    static func updateLastUsedEffortIfEncoded(
        agentKind: AgentProviderKind,
        rawModel: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if agentKind.usesClaudeTooling {
            let specifier = ClaudeModelSpecifier(raw: rawModel)
            guard let effort = specifier.effortLevel,
                  claudeEffort(effort, isSupportedForBaseModelRaw: specifier.baseModel, agentKind: agentKind)
            else {
                return false
            }
            ClaudeAgentToolPreferences.setEffortLevel(
                effort,
                forModelRaw: rawModel,
                agentKind: agentKind,
                defaults: defaults
            )
            return true
        }

        if agentKind == .codexExec {
            let specifier = CodexModelSpecifier(raw: rawModel)
            guard let effort = specifier.reasoningEffort else { return false }
            CodexAgentToolPreferences.setLastUsedReasoningEffort(
                effort,
                forModelRaw: rawModel,
                defaults: defaults
            )
            return true
        }

        return false
    }

    @discardableResult
    static func updateClaudeLastUsedEffortIfEncoded(
        agentKind: AgentProviderKind,
        rawModel: String,
        defaults: UserDefaults = .standard
    ) -> ClaudeCodeEffortLevel? {
        guard agentKind.usesClaudeTooling else { return nil }
        let specifier = ClaudeModelSpecifier(raw: rawModel)
        guard let effort = specifier.effortLevel,
              claudeEffort(effort, isSupportedForBaseModelRaw: specifier.baseModel, agentKind: agentKind),
              updateLastUsedEffortIfEncoded(agentKind: agentKind, rawModel: rawModel, defaults: defaults)
        else {
            return nil
        }
        return effort
    }

    static func expandedClaudeOptions(from baseOptions: [AgentModelOption], agentKind: AgentProviderKind) -> [AgentModelOption] {
        baseOptions.flatMap { option -> [AgentModelOption] in
            if option.isPlaceholderDefault {
                return [option]
            }
            let efforts = supportedClaudeEfforts(forBaseModelRaw: option.rawValue, agentKind: agentKind)
            guard !efforts.isEmpty else { return [option] }
            return efforts.map { effort in
                AgentModelOption(
                    rawValue: ClaudeModelSpecifier.encodedRaw(baseModelRaw: option.rawValue, effort: effort),
                    displayName: "\(option.displayName) \(effort.displayName)",
                    description: option.description,
                    isPlaceholderDefault: false,
                    isProviderDefault: false
                )
            }
        }
    }

    static let claudeMenuEffortOrder: [ClaudeCodeEffortLevel] = [.low, .medium, .high, .xhigh, .max]

    static func supportedClaudeEfforts(forBaseModelRaw baseModelRaw: String, agentKind: AgentProviderKind?) -> [ClaudeCodeEffortLevel] {
        claudeMenuEffortOrder.filter {
            claudeEffort($0, isSupportedForBaseModelRaw: baseModelRaw, agentKind: agentKind)
        }
    }

    /// Returns the effort levels that should appear in the Claude effort
    /// picker for a given model selection. The `modelRaw` may be an encoded
    /// `base:effort` string or a bare base model; the effort suffix is
    /// stripped before evaluating support.
    ///
    /// SEARCH-HELPER: Claude effort picker, XHigh filter, Opus eligibility
    static func supportedClaudeEfforts(
        forSelectedModelRaw modelRaw: String,
        agentKind: AgentProviderKind
    ) -> [ClaudeCodeEffortLevel] {
        let baseModelRaw = ClaudeModelSpecifier(raw: modelRaw).baseModel
        return claudeMenuEffortOrder.filter {
            claudeEffort($0, isSupportedForBaseModelRaw: baseModelRaw, agentKind: agentKind)
        }
    }

    static func claudeEffort(
        _ effort: ClaudeCodeEffortLevel,
        isSupportedForBaseModelRaw baseModelRaw: String?,
        agentKind: AgentProviderKind?
    ) -> Bool {
        ClaudeCompatibleModelCatalogAdapter.claudeEffort(
            effort,
            isSupportedForBaseModelRaw: baseModelRaw,
            agentKind: agentKind
        )
    }

    static func strippedClaudeEffortSuffix(from label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var tokens = trimmed.split(separator: " ").map(String.init)
        guard let last = tokens.last,
              ClaudeCodeEffortLevel.parse(last) != nil
        else {
            return trimmed
        }
        tokens.removeLast()
        return tokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func claudeEffortSortRank(_ effort: ClaudeCodeEffortLevel) -> Int {
        claudeMenuEffortOrder.firstIndex(of: effort) ?? Int.max
    }

    static func claudeBaseModelKey(_ rawModel: String, agentKind: AgentProviderKind) -> String {
        if let normalized = ClaudeCompatibleModelCatalogAdapter.canonicalCompatibleBackendModelRaw(rawModel, for: agentKind) {
            let base = ClaudeModelSpecifier(raw: normalized).baseModel ?? normalized
            if agentKind == .claudeCodeGLM,
               ClaudeCompatibleProviderRuntimeBridge.isDirectSelectableGLMModel(base)
            {
                return "direct:\(base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            }
            if agentKind == .claudeCodeGLM,
               [AgentModel.claudeHaiku.rawValue, AgentModel.claudeSonnet.rawValue, AgentModel.claudeOpus.rawValue].contains(base)
            {
                return "slot:\(base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            }
            return base
        }
        return rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func codexBaseDisplayName(
        forModelSlug modelSlug: String,
        rawModel: String,
        availability: AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]?
    ) -> String {
        let options = options(for: .codexExec, availability: availability, codexDynamicModels: codexDynamicModels)
        if let option = options.first(where: {
            CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: $0.rawValue)
                .caseInsensitiveCompare(modelSlug) == .orderedSame
        }) {
            return AIModel.stripCodexReasoningSuffix(from: option.displayName)
        }
        return AIModel.codexBaseDisplayName(for: modelSlug, fallbackDisplayName: rawModel)
    }

    static func codexEffort(
        _ effort: CodexReasoningEffort,
        isSupportedForModelRaw modelRaw: String,
        availability: AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]?
    ) -> Bool {
        let selectedSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: modelRaw)
        let matchingOptions = options(for: .codexExec, availability: availability, codexDynamicModels: codexDynamicModels)
            .filter {
                CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: $0.rawValue)
                    .caseInsensitiveCompare(selectedSlug) == .orderedSame
            }
        if !matchingOptions.isEmpty {
            let supportedEfforts = Set(matchingOptions.flatMap { option -> [CodexReasoningEffort] in
                var efforts = option.supportedReasoningEfforts
                if let defaultReasoningEffort = option.defaultReasoningEffort {
                    efforts.append(defaultReasoningEffort)
                }
                if let optionEffort = CodexModelSpecifier(raw: option.rawValue).reasoningEffort {
                    efforts.append(optionEffort)
                }
                return efforts
            })
            return supportedEfforts.contains(effort)
        }
        return CodexModelSpecifier(raw: modelRaw).baseModel != nil
    }

    enum OpenCodeVariant: String {
        case none
        case minimal
        case low
        case medium
        case high
        case max
        case xhigh

        init?(rawToken: String) {
            let normalized = rawToken
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            guard !normalized.isEmpty else { return nil }
            switch normalized {
            case "none":
                self = .none
            case "minimal", "min":
                self = .minimal
            case "low":
                self = .low
            case "medium", "med":
                self = .medium
            case "high":
                self = .high
            case "max", "maximum":
                self = .max
            case "xhigh", "x-high", "x high":
                self = .xhigh
            default:
                return nil
            }
        }

        var displayName: String {
            switch self {
            case .none: "None"
            case .minimal: "Minimal"
            case .low: "Low"
            case .medium: "Medium"
            case .high: "High"
            case .max: "Max"
            case .xhigh: "XHigh"
            }
        }
    }

    static func normalizedOpenCodeVariant(
        option: AgentModelOption
    ) -> (
        providerID: String?,
        providerDisplayName: String?,
        baseModelID: String,
        baseDisplayName: String,
        modelDisplayName: String,
        variant: OpenCodeVariant?
    ) {
        let rawValue = option.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = option.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayAnalysis = stripOpenCodeParenthesizedVariant(from: displayName)
        let rawSlashAnalysis = stripOpenCodeSlashVariant(from: rawValue)
        let rawParenAnalysis = stripOpenCodeParenthesizedVariant(from: rawValue)

        let rawVariant = rawSlashAnalysis?.variant ?? rawParenAnalysis?.variant
        let trailingDisplayAnalysis = rawVariant.flatMap { stripOpenCodeTrailingVariantWord(from: displayName, expected: $0) }
        let variant = displayAnalysis?.variant ?? rawVariant ?? trailingDisplayAnalysis?.variant
        let rawBase = normalizedOpenCodeBaseLabel(
            rawSlashAnalysis?.base ?? rawParenAnalysis?.base ?? rawValue,
            fallback: rawValue
        )
        let baseDisplayName = normalizedOpenCodeBaseLabel(
            displayAnalysis?.base ?? trailingDisplayAnalysis?.base ?? displayName,
            fallback: rawBase
        )
        let rawProviderComponents = openCodeRawProviderComponents(from: rawBase)
        let displayProviderComponents = openCodeDisplayProviderComponents(from: baseDisplayName)
        let providerID = rawProviderComponents.map { normalizedOpenCodeGroupingKey($0.providerID) }
            ?? displayProviderComponents.map { normalizedOpenCodeGroupingKey($0.providerDisplayName) }
        let providerDisplayName = displayProviderComponents?.providerDisplayName
            ?? rawProviderComponents.map { humanizedOpenCodePathComponent($0.providerID) }
        let modelDisplayName = displayProviderComponents?.modelDisplayName ?? baseDisplayName
        let baseModelID = normalizedOpenCodeGroupingKey(rawBase)

        return (providerID, providerDisplayName, baseModelID, baseDisplayName, modelDisplayName, variant)
    }

    static func openCodeRawProviderComponents(
        from value: String
    ) -> (providerID: String, modelID: String)? {
        guard let components = openCodeProviderComponents(from: value) else { return nil }
        let providerID = components.provider
        let modelID = components.model
        guard !providerID.isEmpty, !modelID.isEmpty else { return nil }
        return (providerID, modelID)
    }

    static func openCodeProviderComponents(
        from value: String
    ) -> (provider: String, model: String)? {
        let parts = value
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2 else { return nil }

        let providerIndex: Int
        if parts[0].caseInsensitiveCompare("opencode") == .orderedSame {
            guard parts.count >= 3 else { return nil }
            providerIndex = 1
        } else {
            providerIndex = 0
        }

        let modelIndex = providerIndex + 1
        guard modelIndex < parts.count else { return nil }
        return (parts[providerIndex], parts[modelIndex...].joined(separator: "/"))
    }

    static func openCodeDisplayProviderComponents(
        from value: String
    ) -> (providerDisplayName: String, modelDisplayName: String)? {
        guard let components = openCodeProviderComponents(from: value) else { return nil }
        let providerDisplayName = strippedOpenCodeProviderPrefix(from: components.provider)
        let modelDisplayName = components.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerDisplayName.isEmpty, !modelDisplayName.isEmpty else { return nil }
        return (providerDisplayName, modelDisplayName)
    }

    static func strippedOpenCodeProviderPrefix(from value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let prefixes = ["opencode ", "open code "]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let start = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
            return String(trimmed[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    static func humanizedOpenCodePathComponent(_ value: String) -> String {
        let normalized = value
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return value }
        return normalized
            .split(separator: " ")
            .map { token -> String in
                let lower = token.lowercased()
                switch lower {
                case "ai": return "AI"
                case "api": return "API"
                case "gpt": return "GPT"
                case "openai": return "OpenAI"
                case "xai": return "xAI"
                default: return lower.capitalized
                }
            }
            .joined(separator: " ")
    }

    static func stripOpenCodeParenthesizedVariant(
        from value: String
    ) -> (base: String, variant: OpenCodeVariant)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"),
              let openIndex = trimmed.lastIndex(of: "(") else { return nil }
        let suffixStart = trimmed.index(after: openIndex)
        let suffix = String(trimmed[suffixStart ..< trimmed.index(before: trimmed.endIndex)])
        guard let variant = OpenCodeVariant(rawToken: suffix) else { return nil }
        let base = String(trimmed[..<openIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        return (base, variant)
    }

    static func stripOpenCodeSlashVariant(
        from value: String
    ) -> (base: String, variant: OpenCodeVariant)? {
        let trimmed = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
        guard let slashIndex = trimmed.lastIndex(of: "/") else { return nil }
        let suffix = String(trimmed[trimmed.index(after: slashIndex)...])
        guard let variant = OpenCodeVariant(rawToken: suffix) else { return nil }
        let base = String(trimmed[..<slashIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        return (base, variant)
    }

    static func stripOpenCodeTrailingVariantWord(
        from value: String,
        expected: OpenCodeVariant
    ) -> (base: String, variant: OpenCodeVariant)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = trimmed.split(separator: " ").map(String.init)
        guard let last = parts.last,
              let variant = OpenCodeVariant(rawToken: last),
              variant == expected else { return nil }
        parts.removeLast()
        let base = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        return (base, variant)
    }

    static func normalizedOpenCodeBaseLabel(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedOpenCodeGroupingKey(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func openCodeVariantSortRank(_ variant: OpenCodeVariant?) -> Int {
        guard let variant else { return -1 }
        switch variant {
        case .none: return 0
        case .minimal: return 1
        case .low: return 2
        case .medium: return 3
        case .high: return 4
        case .max: return 5
        case .xhigh: return 6
        }
    }

    static func resolvedACPDiscoveredModels(
        for agentKind: AgentProviderKind
    ) -> ACPDiscoveredSessionModels? {
        guard let providerID = agentKind.acpProviderID,
              let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID),
              !snapshot.options.isEmpty
        else {
            return nil
        }
        return snapshot
    }

    static func normalizedAgentKind(_ rawValue: String?) -> AgentProviderKind? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return AgentProviderKind(rawValue: trimmed)
    }

    static func backendIsAvailable(
        _ id: ClaudeCodeCompatibleBackendID,
        store: ClaudeCodeCompatibleBackendStore = .shared
    ) -> Bool {
        let config = store.config(for: id)
        return store.isConfigured(id) && config.isEnabled && config.isValid
    }

    static func isCompatibleBackendAgent(_ agentKind: AgentProviderKind) -> Bool {
        ClaudeCompatibleModelCatalogAdapter.compatibleBackendID(for: agentKind) != nil
    }

    static func defaultCompatibleBackendModelRaw(for agentKind: AgentProviderKind) -> String {
        ClaudeCompatibleModelCatalogAdapter.defaultModelRaw(for: agentKind) ?? AgentModel.defaultModel.rawValue
    }

    static func isAvailable(
        _ model: AgentModel,
        for agentKind: AgentProviderKind,
        availability: AvailabilityContext
    ) -> Bool {
        switch agentKind {
        case .claudeCodeGLM:
            availability.zaiConfigured
        case .kimiCode:
            availability.kimiConfigured
        case .customClaudeCompatible:
            availability.customClaudeCompatibleConfigured
        case .claudeCode, .codexExec, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            true
        }
    }

    static func canonicalModelRaw(_ rawModel: String, for agentKind: AgentProviderKind) -> String {
        guard agentKind == .cursor else { return rawModel }
        return CursorAIModelCatalog.option(matching: rawModel)?.rawValue ?? rawModel
    }

    static func staticOption(_ model: AgentModel, for agentKind: AgentProviderKind) -> AgentModelOption {
        let displayName: String
        let description: String?
        if let compatibleDisplayName = ClaudeCompatibleModelCatalogAdapter.compatibleBackendDisplayName(forRequestedModelRaw: model.rawValue, agentKind: agentKind) {
            displayName = compatibleDisplayName
            description = ClaudeCompatibleModelCatalogAdapter.compatibleBackendDescription(forRequestedModelRaw: model.rawValue, agentKind: agentKind)
        } else {
            displayName = model.displayName
            description = model.description
        }
        return AgentModelOption(
            rawValue: model.rawValue,
            displayName: displayName,
            description: description,
            isPlaceholderDefault: model == .defaultModel,
            isProviderDefault: false,
            effortVariant: agentKind == .codexExec
                ? CodexModelSpecifier(raw: model.rawValue).reasoningEffort.flatMap { effort in
                    CodexModelSpecifier(raw: model.rawValue).baseModel.map {
                        AgentModelEffortVariant(baseModelRaw: $0, reasoningEffort: effort)
                    }
                }
                : nil
        )
    }

    // MARK: - MCP Exact Lookup Helpers

    /// Case-insensitive exact lookup of an agent kind by its raw id string.
    /// Returns `nil` for unknown or empty strings.
    static func selectableAgent(
        matching raw: String,
        availability: AvailabilityContext = .current
    ) -> AgentProviderKind? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let match = AgentProviderKind.allCases.first(where: {
            $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else { return nil }
        guard isAgentAvailable(match, availability: availability) else { return nil }
        return match
    }

    /// Case-insensitive exact lookup of a model option by its raw id string
    /// within the options available for a specific agent kind.
    static func modelOption(
        matching raw: String,
        for agentKind: AgentProviderKind,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentModelOption? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return options(for: agentKind, availability: availability, codexDynamicModels: codexDynamicModels)
            .first { $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Human-readable label for an exact agent+model combination,
    /// suitable for MCP `start_targets` display.
    static func startTargetLabel(
        agentKind: AgentProviderKind,
        option: AgentModelOption
    ) -> String {
        if option.isPlaceholderDefault {
            return "\(agentKind.displayName) Default"
        }
        return "\(agentKind.displayName) \(option.displayName)"
    }

    // MARK: - Discovery DTOs

    /// A stable start target within a model entry — represents one exact runnable combination.
    struct DiscoveryStartTarget {
        let selectionID: AgentModelSelectionID
        let modelRaw: String
        let name: String
        let description: String?
        let reasoningEffort: CodexReasoningEffort?
        let available: Bool
        let isDefault: Bool
        let contextWindowTokens: Int?
    }

    /// A model entry for MCP discovery, optionally containing multiple start targets.
    struct DiscoveryModel {
        let id: String
        let name: String
        let description: String?
        let available: Bool
        let tags: [AgentModelDiscoveryTag]
        let contextWindowTokens: Int?
        let supportedReasoningEfforts: [CodexReasoningEffort]
        let defaultReasoningEffort: CodexReasoningEffort?
        let startTargets: [DiscoveryStartTarget]

        /// The primary model_id for this model — the default target's ID, or the only one.
        var modelID: String? {
            let defaultTarget = startTargets.first(where: \.isDefault) ?? startTargets.first
            return defaultTarget?.selectionID.rawValue
        }

        /// Whether to expose the start_targets array (only when multiple exist).
        var hasMultipleTargets: Bool {
            startTargets.count > 1
        }
    }

    /// Default selection metadata for an agent.
    struct DiscoveryDefaults {
        let modelRaw: String?
        let reasoningEffort: CodexReasoningEffort?
        let selectionID: AgentModelSelectionID?
    }

    /// Full agent entry for MCP discovery response.
    struct DiscoveryAgent {
        let agent: AgentProviderKind
        let description: String
        let available: Bool
        let runtime: String
        let capabilities: [String]
        let defaults: DiscoveryDefaults
        let models: [DiscoveryModel]
    }

    // MARK: - Task Labels

    /// Known task label kinds for MCP agent role defaults.
    typealias TaskLabelKind = AgentTaskLabelKind

    /// Metadata for a task label.
    struct TaskLabel {
        let kind: TaskLabelKind
        let label: String
        let description: String
    }

    /// Selection candidate for explicit role-default resolution.
    struct SelectionCandidate {
        let agent: AgentProviderKind
        let modelRaw: String
    }

    /// Resolved task label with display metadata for MCP discovery.
    struct DiscoveryTaskLabel {
        let label: String
        let description: String
        let resolvedSelection: NormalizedAgentSelection
        let resolvedDisplayName: String
    }

    /// Look up a single task label by kind.
    static func taskLabel(for kind: TaskLabelKind) -> TaskLabel? {
        taskLabels.first { $0.kind == kind }
    }

    /// Known task labels that resolve to a preferred agent+model automatically.
    /// Callers can pass these as `model_id` instead of a full compound identifier.
    static let taskLabels: [TaskLabel] = [
        TaskLabel(kind: .explore, label: "explore", description: "Fast exploration and codebase mapping"),
        TaskLabel(kind: .engineer, label: "engineer", description: "Balanced engineering work"),
        TaskLabel(kind: .pair, label: "pair", description: "Interactive pair programming with highest-tier models"),
        TaskLabel(kind: .design, label: "design", description: "Architecture, design discussions, and creative problem solving")
    ]

    /// Selects the newest provider-advertised member of an approved Codex model family.
    /// This intentionally does not promote unknown families or turn the provider catalog
    /// into product recommendation policy.
    static func preferredCodexFamilyOption(
        _ family: String,
        availability: AvailabilityContext = .current
    ) -> AgentModelOption? {
        preferredCodexFamilyOption(
            family,
            from: options(for: .codexExec, availability: availability)
        )
    }

    static func preferredCodexFamilyOption(
        _ family: String,
        from options: [AgentModelOption]
    ) -> AgentModelOption? {
        let normalizedFamily = family.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedFamily.isEmpty else { return nil }
        let candidates = options.compactMap { option -> (AgentModelOption, [Int])? in
            guard !option.isPlaceholderDefault,
                  let base = CodexModelSpecifier(raw: option.rawValue).baseModel?.lowercased(),
                  let version = codexVersionComponents(baseModel: base, family: normalizedFamily)
            else { return nil }
            return (option, version)
        }
        guard let newestVersion = candidates.map(\.1).max(by: codexVersionIsEarlier) else { return nil }
        return candidates.first { $0.1 == newestVersion }?.0
    }

    static func preferredCodexFamilyModelRaw(
        _ family: String,
        effort: CodexReasoningEffort,
        availability: AvailabilityContext = .current
    ) -> String? {
        guard let option = preferredCodexFamilyOption(family, availability: availability),
              let base = CodexModelSpecifier(raw: option.rawValue).baseModel
        else { return nil }
        let desired = "\(base)-\(effort.rawValue)"
        return options(for: .codexExec, availability: availability).contains {
            $0.rawValue.caseInsensitiveCompare(desired) == .orderedSame
        } ? desired : nil
    }

    static func codexVersionComponents(baseModel: String, family: String) -> [Int]? {
        let prefix = "gpt-"
        let suffix = "-\(family)"
        guard baseModel.hasPrefix(prefix), baseModel.hasSuffix(suffix) else { return nil }
        let versionEnd = baseModel.index(baseModel.endIndex, offsetBy: -suffix.count)
        let versionStart = baseModel.index(baseModel.startIndex, offsetBy: prefix.count)
        let rawVersion = String(baseModel[versionStart ..< versionEnd])
        let components = rawVersion.split(separator: ".").compactMap { Int($0) }
        guard !components.isEmpty, components.count == rawVersion.split(separator: ".").count else { return nil }
        return components
    }

    static func codexVersionIsEarlier(_ lhs: [Int], _ rhs: [Int]) -> Bool {
        let count = max(lhs.count, rhs.count)
        for index in 0 ..< count {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    /// Explicit candidate chains per role. Order matters: first available wins.
    static func candidateChain(
        for kind: TaskLabelKind,
        availability: AvailabilityContext
    ) -> [SelectionCandidate] {
        let lunaLow = preferredCodexFamilyModelRaw("luna", effort: .low, availability: availability)
            ?? AgentModel.gpt6LunaLow.rawValue
        let solMedium = preferredCodexFamilyModelRaw("sol", effort: .medium, availability: availability)
            ?? AgentModel.gpt61SolMedium.rawValue
        let solHigh = preferredCodexFamilyModelRaw("sol", effort: .high, availability: availability)
            ?? AgentModel.gpt61SolHigh.rawValue
        return switch kind {
        case .explore:
            [
                SelectionCandidate(agent: .codexExec, modelRaw: lunaLow),
                SelectionCandidate(agent: .codexExec, modelRaw: AgentModel.gpt61SolLow.rawValue),
                SelectionCandidate(agent: .claudeCode, modelRaw: ClaudeModelSpecifier.encodedRaw(baseModelRaw: AgentModel.claudeSonnet.rawValue, effort: .high)),
                SelectionCandidate(agent: .claudeCode, modelRaw: AgentModel.claudeHaiku.rawValue),
                SelectionCandidate(agent: .claudeCodeGLM, modelRaw: AgentModel.claudeHaiku.rawValue),
                SelectionCandidate(agent: .kimiCode, modelRaw: AgentModel.kimiCode.rawValue),
                SelectionCandidate(agent: .customClaudeCompatible, modelRaw: defaultCompatibleBackendModelRaw(for: .customClaudeCompatible)),
                SelectionCandidate(agent: .codexExec, modelRaw: AgentModel.gpt54MiniMedium.rawValue),
                SelectionCandidate(agent: .codexExec, modelRaw: AgentModel.codexMini.rawValue),
                SelectionCandidate(agent: .cursor, modelRaw: AgentModel.cursorAuto.rawValue),
                SelectionCandidate(agent: .grokBuild, modelRaw: AgentModel.defaultModel.rawValue)
            ]
        case .engineer:
            [
                SelectionCandidate(agent: .codexExec, modelRaw: solMedium)
            ] + claudeRoleCandidates(baseModelRaw: AgentModel.claudeSonnet.rawValue) + [
                SelectionCandidate(agent: .grokBuild, modelRaw: AgentModel.defaultModel.rawValue)
            ]
        case .pair:
            [
                SelectionCandidate(agent: .codexExec, modelRaw: solHigh)
            ] + claudeRoleCandidates(baseModelRaw: AgentModel.claudeOpus.rawValue) + [
                SelectionCandidate(agent: .grokBuild, modelRaw: AgentModel.defaultModel.rawValue)
            ]
        case .design:
            claudeRoleCandidates(baseModelRaw: AgentModel.claudeOpus.rawValue) + [
                SelectionCandidate(agent: .codexExec, modelRaw: solMedium),
                SelectionCandidate(agent: .grokBuild, modelRaw: AgentModel.defaultModel.rawValue)
            ]
        }
    }

    static func claudeRoleCandidates(baseModelRaw: String) -> [SelectionCandidate] {
        [
            SelectionCandidate(agent: .claudeCode, modelRaw: baseModelRaw),
            SelectionCandidate(agent: .claudeCodeGLM, modelRaw: baseModelRaw),
            SelectionCandidate(agent: .kimiCode, modelRaw: AgentModel.kimiCode.rawValue),
            SelectionCandidate(agent: .customClaudeCompatible, modelRaw: defaultCompatibleBackendModelRaw(for: .customClaudeCompatible)),
            SelectionCandidate(agent: .cursor, modelRaw: AgentModel.cursorComposer2.rawValue)
        ]
    }

    /// Checks if a candidate agent+model is currently available.
    static func isCandidateAvailable(
        _ candidate: SelectionCandidate,
        availability: AvailabilityContext
    ) -> Bool {
        guard isAgentAvailable(candidate.agent, availability: availability) else { return false }
        // For non-Codex agents, validate the model is known and available
        if candidate.agent != .codexExec {
            return isValid(rawModel: candidate.modelRaw, for: candidate.agent, availability: availability)
        }
        // For Codex, check exact option match for availability-sensitive defaults
        if modelOption(matching: candidate.modelRaw, for: candidate.agent, availability: availability) != nil {
            return true
        }
        // If no dynamic models loaded yet, allow static fallback
        let allOptions = options(for: candidate.agent, availability: availability)
        let hasDynamicModels = allOptions.contains(where: \.isProviderDefault)
        if !hasDynamicModels {
            return AgentModel(rawValue: candidate.modelRaw)?.isValidFor(candidate.agent) == true
        }
        return false
    }

    /// Resolves a task label to the best available agent+model using explicit candidate chains.
    static func resolveTaskLabel(
        _ label: String,
        availability: AvailabilityContext = .current
    ) -> NormalizedAgentSelection? {
        let lowered = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entry = taskLabels.first(where: { $0.label == lowered }) else { return nil }
        return resolveTaskLabelKind(entry.kind, availability: availability)
    }

    /// Resolves a task label kind to the best available agent+model.
    static func resolveTaskLabelKind(
        _ kind: TaskLabelKind,
        availability: AvailabilityContext = .current
    ) -> NormalizedAgentSelection? {
        let chain = candidateChain(for: kind, availability: availability)
        for candidate in chain {
            if isCandidateAvailable(candidate, availability: availability) {
                return NormalizedAgentSelection(agent: candidate.agent, modelRaw: candidate.modelRaw)
            }
        }
        return nil
    }

    /// Builds discovery task labels with resolved selections for MCP list_agents output.
    static func discoveryTaskLabels(
        availability: AvailabilityContext = .current
    ) -> [DiscoveryTaskLabel] {
        taskLabels.compactMap { entry in
            guard let resolved = resolveTaskLabelKind(entry.kind, availability: availability) else { return nil }
            let selectionID = AgentModelSelectionID(agentRaw: resolved.agent.rawValue, modelRaw: resolved.modelRaw)
            let name = displayName(for: resolved.modelRaw, agentKind: resolved.agent, availability: availability)
            return DiscoveryTaskLabel(
                label: entry.label,
                description: entry.description,
                resolvedSelection: resolved,
                resolvedDisplayName: "\(resolved.agent.displayName) \(name)"
            )
        }
    }

    // MARK: - Discovery APIs

    /// Builds a comprehensive discovery payload for all agents, suitable for `list_agents`.
    static func discoveryAgents(
        availability: AvailabilityContext = .current,
        surface: AgentSelectionSurface = .general
    ) -> [DiscoveryAgent] {
        AgentProviderKind.allCases
            .filter { surface.allows($0) }
            .map { agent in
                discoveryAgent(agent, availability: availability, surface: surface)
            }
    }

    /// Resolves a selection ID string to an agent + modelRaw pair.
    /// Returns `nil` if the selection ID is malformed or the agent is unknown.
    static func resolveSelectionID(
        _ raw: String,
        availability: AvailabilityContext = .current
    ) -> NormalizedAgentSelection? {
        guard let parsed = AgentModelSelectionID.parse(raw) else { return nil }
        guard let agent = AgentProviderKind(rawValue: parsed.agentRaw) else { return nil }
        // For non-Codex agents, validate the model is known
        if agent != .codexExec {
            guard isValid(rawModel: parsed.modelRaw, for: agent, availability: availability) else {
                return nil
            }
        }
        return NormalizedAgentSelection(agent: agent, modelRaw: parsed.modelRaw)
    }

    // MARK: - Discovery Internals

    static func discoveryAgent(
        _ agent: AgentProviderKind,
        availability: AvailabilityContext,
        modelOptions: [AgentModelOption]? = nil,
        preferredModelRaw: String? = nil,
        surface: AgentSelectionSurface = .general
    ) -> DiscoveryAgent {
        let available = surface.eligibility(for: agent, availability: availability).isEligible
        let agentOptions = modelOptions ?? options(for: agent, availability: availability, surface: surface)
        let defaultRaw = available ? preferredModelRaw ?? defaultModelRaw(for: agent, availability: availability, surface: surface) : nil

        let models: [DiscoveryModel] = if agent == .codexExec {
            codexDiscoveryModels(
                from: agentOptions,
                agent: agent,
                defaultModelRaw: defaultRaw ?? ""
            )
        } else if agent.usesClaudeTooling {
            claudeDiscoveryModels(
                from: agentOptions,
                agent: agent,
                defaultModelRaw: defaultRaw ?? ""
            )
        } else {
            agentOptions.map { option in
                discoveryModel(option, agent: agent, defaultModelRaw: defaultRaw ?? "")
            }
        }

        // Only emit default selection_id for available agents
        let defaultSelectionID: AgentModelSelectionID? = {
            guard available, let defaultRaw, !defaultRaw.isEmpty else { return nil }
            return AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: defaultRaw)
        }()

        return DiscoveryAgent(
            agent: agent,
            description: agent.agentDescription,
            available: available,
            runtime: agent.runtimeKind,
            capabilities: discoveryCapabilities(for: agent),
            defaults: DiscoveryDefaults(
                modelRaw: defaultRaw,
                reasoningEffort: nil,
                selectionID: defaultSelectionID
            ),
            models: models
        )
    }

    /// Builds Codex discovery models using the existing family-collapsing logic
    /// from `codexMenu(for:)`, so MCP discovery stays in sync with the UI grouping.
    /// Each collapsed family becomes one DiscoveryModel with multiple start_targets.
    static func codexDiscoveryModels(
        from options: [AgentModelOption],
        agent: AgentProviderKind,
        defaultModelRaw: String
    ) -> [DiscoveryModel] {
        let menu = codexMenu(for: options)
        var models: [DiscoveryModel] = []

        // Include the placeholder "default" entry if present
        if let defaultOption = menu.defaultOption {
            models.append(discoveryModel(
                defaultOption, agent: agent, defaultModelRaw: defaultModelRaw
            ))
        }

        // Each grouped family becomes a model with nested start_targets
        for group in menu.groups {
            let targets = group.options.map { option -> DiscoveryStartTarget in
                let selectionID = AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: option.rawValue)
                let specifier = CodexModelSpecifier(raw: option.rawValue)
                let contextWindow: Int? = AgentModel(rawValue: option.rawValue)?.contextWindowTokens
                return DiscoveryStartTarget(
                    selectionID: selectionID,
                    modelRaw: option.rawValue,
                    name: "\(agent.displayName) \(option.displayName)",
                    description: option.description,
                    reasoningEffort: specifier.reasoningEffort,
                    available: true,
                    isDefault: option.isProviderDefault || option.rawValue.caseInsensitiveCompare(defaultModelRaw) == .orderedSame,
                    contextWindowTokens: contextWindow
                )
            }
            // Use the first option's metadata for family-level fields
            let representative = group.options.first
            let allEfforts = Set(group.options.flatMap { option in
                option.supportedReasoningEfforts
                    + [CodexModelSpecifier(raw: option.rawValue).reasoningEffort].compactMap(\.self)
            })
            let defaultEffort = representative?.defaultReasoningEffort
                ?? group.options.first(where: \.isProviderDefault)
                .flatMap { CodexModelSpecifier(raw: $0.rawValue).reasoningEffort }
            let familyDescription = representative?.description

            // Union child tags, de-duplicated, in fixed display order
            let allTags: [AgentModelDiscoveryTag] = {
                let childTags = Set(group.options.flatMap { option -> [AgentModelDiscoveryTag] in
                    AgentModel(rawValue: option.rawValue)?.discoveryTags
                        ?? AgentModelDiscoveryTag.infer(from: option.rawValue)
                })
                return AgentModelDiscoveryTag.displayOrder.filter(childTags.contains)
            }()

            models.append(DiscoveryModel(
                id: group.baseModelID,
                name: group.displayName,
                description: familyDescription,
                available: true,
                tags: allTags,
                contextWindowTokens: nil,
                supportedReasoningEfforts: CodexReasoningEffort.displayOrder.filter(allEfforts.contains),
                defaultReasoningEffort: defaultEffort,
                startTargets: targets
            ))
        }

        return models
    }

    static func claudeDiscoveryModels(
        from options: [AgentModelOption],
        agent: AgentProviderKind,
        defaultModelRaw: String
    ) -> [DiscoveryModel] {
        let menu = claudeMenu(for: options, agentKind: agent)
        var models: [DiscoveryModel] = []

        if let defaultOption = menu.defaultOption {
            models.append(discoveryModel(defaultOption, agent: agent, defaultModelRaw: defaultModelRaw))
        }

        for group in menu.groups {
            let targets = group.options.map { option -> DiscoveryStartTarget in
                let selectionID = AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: option.rawValue)
                let specifier = ClaudeModelSpecifier(raw: option.rawValue)
                let effortDisplayName = specifier.effortLevel?.displayName
                let targetNameSuffix = effortDisplayName.map { "\(group.displayName) \($0)" } ?? option.displayName
                let contextWindow = ClaudeCompatibleModelCatalogAdapter.contextWindowTokens(
                    forRequestedModelRaw: option.rawValue,
                    agentKind: agent
                ) ?? AgentModel.resolvedModel(forRaw: option.rawValue, agentKind: agent)?.contextWindowTokens
                return DiscoveryStartTarget(
                    selectionID: selectionID,
                    modelRaw: option.rawValue,
                    name: "\(agent.displayName) \(targetNameSuffix)",
                    description: option.description,
                    reasoningEffort: nil,
                    available: true,
                    isDefault: option.rawValue.caseInsensitiveCompare(defaultModelRaw) == .orderedSame,
                    contextWindowTokens: contextWindow
                )
            }

            let representative = group.options.first
            let representativeModel = AgentModel.resolvedModel(forRaw: group.baseModelRaw, agentKind: agent)
            let childTags = Set(group.options.flatMap { option -> [AgentModelDiscoveryTag] in
                AgentModel.resolvedModel(forRaw: option.rawValue, agentKind: agent)?.discoveryTags
                    ?? AgentModelDiscoveryTag.infer(from: option.rawValue)
            })
            let tags = AgentModelDiscoveryTag.displayOrder.filter(childTags.contains)

            models.append(DiscoveryModel(
                id: group.baseModelRaw,
                name: group.displayName,
                description: representative?.description,
                available: true,
                tags: tags,
                contextWindowTokens: ClaudeCompatibleModelCatalogAdapter.contextWindowTokens(
                    forRequestedModelRaw: group.baseModelRaw,
                    agentKind: agent
                ) ?? representativeModel?.contextWindowTokens,
                supportedReasoningEfforts: [],
                defaultReasoningEffort: nil,
                startTargets: targets
            ))
        }

        return models
    }

    static func discoveryModel(
        _ option: AgentModelOption,
        agent: AgentProviderKind,
        defaultModelRaw: String
    ) -> DiscoveryModel {
        let selectionID = AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: option.rawValue)
        let staticModel = AgentModel(rawValue: option.rawValue)
        let contextWindow = staticModel?.contextWindowTokens
        let tags = staticModel?.discoveryTags ?? AgentModelDiscoveryTag.infer(from: option.rawValue)

        let target = DiscoveryStartTarget(
            selectionID: selectionID,
            modelRaw: option.rawValue,
            name: startTargetLabel(agentKind: agent, option: option),
            description: option.description,
            reasoningEffort: option.defaultReasoningEffort,
            available: true,
            isDefault: option.rawValue.caseInsensitiveCompare(defaultModelRaw) == .orderedSame,
            contextWindowTokens: contextWindow
        )

        return DiscoveryModel(
            id: option.rawValue,
            name: option.displayName,
            description: option.description,
            available: true,
            tags: tags,
            contextWindowTokens: contextWindow,
            supportedReasoningEfforts: option.supportedReasoningEfforts,
            defaultReasoningEffort: option.defaultReasoningEffort,
            startTargets: [target]
        )
    }

    static func discoveryCapabilities(for agent: AgentProviderKind) -> [String] {
        // Resolve granted tools directly from policy to avoid @MainActor dependency
        // on AgentModeMCPPolicyInstaller.
        let grantedTools = AgentModeMCPToolPolicy.grantedTools(forAgent: agent)
        let grantedCaps = grantedTools.reduce(into: Set<MCPToolCapability>()) { result, tool in
            result.formUnion(MCPToolCapabilities.capabilities(for: tool))
        }
        return grantedCaps.map(\.externalName).sorted()
    }
}
