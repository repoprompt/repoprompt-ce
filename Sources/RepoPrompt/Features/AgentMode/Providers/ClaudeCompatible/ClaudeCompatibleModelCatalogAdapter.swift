import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider

/// Model-catalog seam for the Claude-compatible plugin path.
///
/// The provider package owns Claude-compatible catalog strings/DTO metadata. This
/// adapter maps those DTOs back onto RepoPrompt's stable `AgentModel` raw values,
/// option DTOs, defaults, and validation semantics.
enum ClaudeCompatibleModelCatalogAdapter {
    static func catalogSnapshot(
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        includeClaudeEffortVariants: Bool = true
    ) -> ClaudeCompatiblePluginModelCatalogSnapshot? {
        guard let pluginID = ClaudeCompatiblePluginBridge.pluginID(for: agentKind) else { return nil }
        let snapshot = pluginCatalogSnapshot(
            pluginID: pluginID,
            agentKind: agentKind,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
        let mappedOptions = AgentModelCatalog.isAgentAvailable(agentKind, availability: availability)
            ? snapshot.options.map { canonicalPluginModelOption($0, for: agentKind) }
            : []
        return ClaudeCompatiblePluginModelCatalogSnapshot(
            pluginID: snapshot.pluginID,
            defaultModelRaw: canonicalModelRaw(snapshot.defaultModelRaw, for: agentKind),
            options: mappedOptions
        )
    }

    static func defaultModelRaw(
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current
    ) -> String? {
        guard let pluginID = ClaudeCompatiblePluginBridge.pluginID(for: agentKind) else { return nil }
        return canonicalModelRaw(
            pluginCatalogSnapshot(
                pluginID: pluginID,
                agentKind: agentKind,
                includeClaudeEffortVariants: false
            ).defaultModelRaw,
            for: agentKind
        )
    }

    static func options(
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption]? {
        guard let snapshot = catalogSnapshot(
            for: agentKind,
            availability: availability,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        ) else { return nil }
        let baseOptions = includeClaudeEffortVariants
            ? catalogSnapshot(for: agentKind, availability: availability, includeClaudeEffortVariants: false)?.options ?? []
            : []
        let builtIn = snapshot.options.map { option in
            let parsed = ClaudeModelSpecifier(raw: option.rawValue)
            let base = baseOptions.first { candidate in
                candidate.rawValue == parsed.baseModel
                    && candidate.supportedEffortLevels.contains(parsed.effortLevel?.rawValue ?? "")
            }
            let effort = parsed.effortLevel.flatMap { CodexReasoningEffort.parse($0.rawValue) }
            return modelOption(
                from: option,
                for: agentKind,
                effortVariant: base.flatMap { base in
                    effort.map { AgentModelEffortVariant(baseModelRaw: base.rawValue, reasoningEffort: $0) }
                },
                supportedEffortRawValues: base?.supportedEffortLevels ?? option.supportedEffortLevels
            )
        }
        guard agentKind == .claudeCode, !builtIn.isEmpty else { return builtIn }
        // Last, so no "first option" fallback can ever land on a discovered model.
        return builtIn + discoveredOptions(includeEffortVariants: includeClaudeEffortVariants)
    }

    private static func discoveredOptions(includeEffortVariants: Bool) -> [AgentModelOption] {
        ClaudeDiscoveredModelStore.current.models.entries.flatMap { entry -> [AgentModelOption] in
            let efforts: [ClaudeCodeEffortLevel?] = includeEffortVariants && !entry.efforts.isEmpty ? entry.efforts : [nil]
            return efforts.map { effort in
                AgentModelOption(
                    rawValue: effort.map { ClaudeModelSpecifier.encodedRaw(baseModelRaw: entry.id, effort: $0) } ?? entry.id,
                    displayName: effort.map { "\(entry.displayName) \($0.displayName)" } ?? entry.displayName,
                    description: entry.description,
                    isPlaceholderDefault: false,
                    isProviderDefault: false,
                    supportedReasoningEffortRawValues: entry.efforts.map(\.rawValue),
                    effortVariant: effort.flatMap { CodexReasoningEffort.parse($0.rawValue) }.map {
                        AgentModelEffortVariant(baseModelRaw: entry.id, reasoningEffort: $0)
                    }
                )
            }
        }
    }

    /// `isValid` keeps any well-formed saved ID usable. A new explicit request is held to the
    /// listed models, so a mistyped ID is refused instead of failing after launch.
    static func isUnsupportedNativeSelection(_ rawModel: String, for agentKind: AgentProviderKind) -> Bool {
        guard agentKind == .claudeCode else { return false }
        let selection = ClaudeModelSpecifier(raw: rawModel)
        guard let base = selection.baseModel, ClaudeDiscoveredModels.isUnknownConcreteID(base) else { return false }
        guard let entry = ClaudeDiscoveredModelStore.current.models.entry(for: base) else { return true }
        return selection.explicitEffortLevel.map { !entry.efforts.contains($0) } ?? false
    }

    static func modelOptions(
        from pluginOptions: [ClaudeCompatiblePluginModelOption],
        for agentKind: AgentProviderKind
    ) -> [AgentModelOption] {
        pluginOptions.map { modelOption(from: $0, for: agentKind) }
    }

    static func compatibleBackendModelBehavior(
        for agentKind: AgentProviderKind
    ) -> ClaudeCodeCompatibleBackendConfig.ModelBehavior? {
        compatibleBackendConfig(for: agentKind)?.modelBehavior
    }

    static func compatibleBackendDisplayName(
        forRequestedModelRaw rawModel: String?,
        agentKind: AgentProviderKind
    ) -> String? {
        optionMetadata(forRequestedModelRaw: rawModel, agentKind: agentKind)?.displayName
    }

    static func compatibleBackendDescription(
        forRequestedModelRaw rawModel: String?,
        agentKind: AgentProviderKind
    ) -> String? {
        optionMetadata(forRequestedModelRaw: rawModel, agentKind: agentKind)?.description
    }

    static func contextWindowTokens(
        forRequestedModelRaw rawModel: String?,
        agentKind: AgentProviderKind
    ) -> Int? {
        guard let config = compatibleBackendConfig(for: agentKind) else { return nil }
        if let window = config.contextWindowTokens, ClaudeCompatibleBackendLimits.contextWindowTokens.contains(window) {
            return window
        }
        guard let baseRaw = canonicalCompatibleBackendBaseRaw(rawModel, for: agentKind) else { return nil }
        let backendModelID = directBackendModelID(forCanonicalBaseRaw: baseRaw, agentKind: agentKind)
            ?? backendModelID(forCanonicalSlotRaw: baseRaw, config: config)
        return ClaudeCompatibleProviderRuntimeBridge.contextWindowTokens(forGLMBackendModelID: backendModelID)
    }

    static func canonicalCompatibleBackendBaseRaw(_ rawModel: String?, for agentKind: AgentProviderKind) -> String? {
        guard let id = compatibleBackendID(for: agentKind),
              let config = compatibleBackendConfig(for: agentKind) else { return nil }
        switch config.modelBehavior {
        case .noModel:
            let specifier = ClaudeModelSpecifier(raw: rawModel)
            guard specifier.effortLevel == nil else { return nil }
            let base = specifier.baseModel ?? noModelRawValue(for: id)
            return base.caseInsensitiveCompare(noModelRawValue(for: id)) == .orderedSame ? noModelRawValue(for: id) : nil
        case .claudeSlotMapping:
            let specifier = ClaudeModelSpecifier(raw: rawModel)
            let base = specifier.baseModel
            if id == .glmZAI,
               let base,
               ClaudeCompatibleProviderRuntimeBridge.isDirectSelectableGLMModel(base)
            {
                return base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            return ClaudeCodeGLMIntegration.normalizedSlotModel(
                base,
                config: config
            )
        }
    }

    static func canonicalCompatibleBackendModelRaw(_ rawModel: String?, for agentKind: AgentProviderKind) -> String? {
        let specifier = ClaudeModelSpecifier(raw: rawModel)
        guard let base = canonicalCompatibleBackendBaseRaw(specifier.baseModel, for: agentKind) else { return rawModel }
        if let effort = specifier.effortLevel {
            return ClaudeModelSpecifier.encodedRaw(baseModelRaw: base, effort: effort)
        }
        return base
    }

    static func canonicalClaudeGLMModelRaw(_ rawModel: String?) -> String? {
        guard let rawModel = normalizedRawModel(rawModel) else {
            return ClaudeCodeGLMIntegration.normalizedGLMModel(nil)
        }
        let specifier = ClaudeModelSpecifier(raw: rawModel)
        guard let baseModel = specifier.baseModel else {
            return rawModel
        }
        if ClaudeCompatibleProviderRuntimeBridge.isDirectSelectableGLMModel(baseModel) {
            let directBase = baseModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let effort = specifier.effortLevel {
                return ClaudeModelSpecifier.encodedRaw(baseModelRaw: directBase, effort: effort)
            }
            return directBase
        }
        guard let mappedBaseModel = ClaudeCodeGLMIntegration.normalizedGLMModel(baseModel) else {
            return rawModel
        }
        if let effort = specifier.effortLevel {
            return ClaudeModelSpecifier.encodedRaw(baseModelRaw: mappedBaseModel, effort: effort)
        }
        return mappedBaseModel
    }

    static func isValid(
        rawModel: String,
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> Bool? {
        guard ClaudeCompatiblePluginBridge.pluginID(for: agentKind) != nil else { return nil }
        guard AgentModelCatalog.isAgentAvailable(agentKind, availability: availability) else { return false }
        let normalized = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        if compatibleBackendID(for: agentKind) != nil {
            return isValidCompatibleBackendModel(normalized, for: agentKind, availability: availability)
        }

        let specifier = ClaudeModelSpecifier(raw: normalized)
        guard let baseModel = specifier.baseModel else {
            if let effort = specifier.effortLevel {
                return claudeEffort(effort, isSupportedForBaseModelRaw: nil, agentKind: agentKind)
            }
            return agentKind == .claudeCode
        }
        if agentKind == .claudeCode, ClaudeDiscoveredModels.isUnknownConcreteID(baseModel) { return true }
        if let effort = specifier.effortLevel,
           !claudeEffort(effort, isSupportedForBaseModelRaw: baseModel, agentKind: agentKind)
        {
            return false
        }
        guard let known = AgentModel.resolvedModel(forRaw: baseModel, agentKind: agentKind) else { return false }
        guard known.isValidFor(agentKind) else { return false }
        return known.isAvailable
    }

    static func claudeEffort(
        _ effort: ClaudeCodeEffortLevel,
        isSupportedForBaseModelRaw baseModelRaw: String?,
        agentKind: AgentProviderKind?
    ) -> Bool {
        if let agentKind, compatibleBackendModelBehavior(for: agentKind) == .noModel {
            return false
        }
        if agentKind == .claudeCode, let baseModelRaw,
           let entry = ClaudeDiscoveredModelStore.current.models.entry(for: baseModelRaw)
        {
            return entry.efforts.contains(effort)
        }
        guard effort == .xhigh else { return true }
        if let agentKind, compatibleBackendID(for: agentKind) != nil {
            guard let baseModelRaw,
                  let config = compatibleBackendConfig(for: agentKind),
                  let canonicalBase = canonicalCompatibleBackendBaseRaw(baseModelRaw, for: agentKind)
            else {
                return false
            }
            let backendModelID = directBackendModelID(forCanonicalBaseRaw: canonicalBase, agentKind: agentKind)
                ?? backendModelID(forCanonicalSlotRaw: canonicalBase, config: config)
            return ClaudeCompatibleProviderRuntimeBridge.supportsGLMXHighEffort(backendModelID: backendModelID)
        }
        guard let baseModelRaw else { return false }
        let normalized = baseModelRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A saved model missing from the stored list keeps every effort it may have been saved with.
        return claudeXHighEligibleBaseRaws.contains(normalized)
            || (agentKind == .claudeCode && ClaudeDiscoveredModels.isUnknownConcreteID(normalized))
    }

    private static func pluginCatalogSnapshot(
        pluginID: ClaudeCompatiblePluginID,
        agentKind: AgentProviderKind,
        includeClaudeEffortVariants: Bool
    ) -> ClaudeCompatiblePluginModelCatalogSnapshot {
        ClaudeCompatibleProviderRuntimeBridge.modelCatalogSnapshot(
            pluginID: pluginID,
            backendConfig: compatibleBackendConfig(for: agentKind),
            includeEffortVariants: includeClaudeEffortVariants
        )
    }

    private static func canonicalPluginModelOption(
        _ option: ClaudeCompatiblePluginModelOption,
        for agentKind: AgentProviderKind
    ) -> ClaudeCompatiblePluginModelOption {
        ClaudeCompatiblePluginModelOption(
            rawValue: canonicalModelRaw(option.rawValue, for: agentKind),
            displayName: option.displayName,
            description: option.description,
            isPlaceholderDefault: option.isPlaceholderDefault,
            isProviderDefault: option.isProviderDefault,
            supportedEffortLevels: option.supportedEffortLevels
        )
    }

    private static func modelOption(
        from option: ClaudeCompatiblePluginModelOption,
        for agentKind: AgentProviderKind,
        effortVariant: AgentModelEffortVariant? = nil,
        supportedEffortRawValues: [String]? = nil
    ) -> AgentModelOption {
        AgentModelOption(
            rawValue: canonicalModelRaw(option.rawValue, for: agentKind),
            displayName: agentKind == .claudeCode
                ? ClaudeDiscoveredModelStore.current.models.labeled(option.displayName, alias: ClaudeModelSpecifier(raw: option.rawValue).baseModel)
                : option.displayName,
            description: option.description,
            isPlaceholderDefault: option.isPlaceholderDefault,
            isProviderDefault: option.isProviderDefault,
            supportedReasoningEffortRawValues: supportedEffortRawValues ?? option.supportedEffortLevels,
            effortVariant: effortVariant
        )
    }

    private static func optionMetadata(
        forRequestedModelRaw rawModel: String?,
        agentKind: AgentProviderKind
    ) -> ClaudeCompatiblePluginModelOption? {
        guard let pluginID = ClaudeCompatiblePluginBridge.pluginID(for: agentKind),
              let canonical = canonicalCompatibleBackendBaseRaw(rawModel, for: agentKind) else { return nil }
        let snapshot = pluginCatalogSnapshot(
            pluginID: pluginID,
            agentKind: agentKind,
            includeClaudeEffortVariants: false
        )
        return snapshot.options.first {
            canonicalModelRaw($0.rawValue, for: agentKind).caseInsensitiveCompare(canonical) == .orderedSame
        }
    }

    private static func canonicalModelRaw(_ rawValue: String, for agentKind: AgentProviderKind) -> String {
        let specifier = ClaudeModelSpecifier(raw: rawValue)
        guard let baseModel = specifier.baseModel else {
            return AgentModel.defaultModel.rawValue
        }
        let canonicalBase = canonicalBaseModelRaw(baseModel, for: agentKind) ?? baseModel
        if let effort = specifier.effortLevel {
            return ClaudeModelSpecifier.encodedRaw(baseModelRaw: canonicalBase, effort: effort)
        }
        return canonicalBase
    }

    private static func canonicalBaseModelRaw(_ rawValue: String, for agentKind: AgentProviderKind) -> String? {
        if let compatible = canonicalCompatibleBackendBaseRaw(rawValue, for: agentKind) {
            return compatible
        }
        if rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame {
            return AgentModel.defaultModel.rawValue
        }
        if let known = AgentModel(rawValue: rawValue) {
            return known.rawValue
        }
        if agentKind == .claudeCodeGLM,
           let mapped = ClaudeCodeGLMIntegration.normalizedGLMModel(rawValue)
        {
            return mapped
        }
        return nil
    }

    private static func isValidCompatibleBackendModel(
        _ rawModel: String,
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> Bool {
        guard AgentModelCatalog.isAgentAvailable(agentKind, availability: availability) else { return false }
        guard let config = compatibleBackendConfig(for: agentKind) else { return false }
        let specifier = ClaudeModelSpecifier(raw: rawModel)
        switch config.modelBehavior {
        case .noModel:
            guard specifier.effortLevel == nil,
                  let base = specifier.baseModel else { return false }
            return compatibleBackendID(for: agentKind).map { base.caseInsensitiveCompare(noModelRawValue(for: $0)) == .orderedSame } ?? false
        case .claudeSlotMapping:
            guard let canonical = canonicalCompatibleBackendModelRaw(rawModel, for: agentKind) else { return false }
            let canonicalSpecifier = ClaudeModelSpecifier(raw: canonical)
            guard let base = canonicalSpecifier.baseModel else { return false }
            let validSlotBase = [AgentModel.claudeHaiku.rawValue, AgentModel.claudeSonnet.rawValue, AgentModel.claudeOpus.rawValue].contains(base)
            let validDirectBase = directBackendModelID(forCanonicalBaseRaw: base, agentKind: agentKind) != nil
            guard validSlotBase || validDirectBase else { return false }
            if let effort = canonicalSpecifier.effortLevel {
                return claudeEffort(effort, isSupportedForBaseModelRaw: base, agentKind: agentKind)
            }
            return true
        }
    }

    private static func directBackendModelID(
        forCanonicalBaseRaw baseRaw: String,
        agentKind: AgentProviderKind
    ) -> String? {
        guard agentKind == .claudeCodeGLM,
              ClaudeCompatibleProviderRuntimeBridge.isDirectSelectableGLMModel(baseRaw)
        else { return nil }
        return baseRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func backendModelID(
        forCanonicalSlotRaw slotRaw: String,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> String? {
        guard case let .claudeSlotMapping(mapping) = config.modelBehavior else { return nil }
        let normalized = mapping.normalized
        switch slotRaw {
        case AgentModel.claudeHaiku.rawValue:
            return normalized.haiku
        case AgentModel.claudeSonnet.rawValue:
            return normalized.sonnet
        case AgentModel.claudeOpus.rawValue:
            return normalized.opus
        default:
            return nil
        }
    }

    static func compatibleBackendID(for agentKind: AgentProviderKind) -> ClaudeCodeCompatibleBackendID? {
        switch agentKind {
        case .claudeCodeGLM:
            .glmZAI
        case .kimiCode:
            .kimi
        case .customClaudeCompatible:
            .custom
        case .claudeCode, .codexExec, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            nil
        }
    }

    private static func compatibleBackendConfig(for agentKind: AgentProviderKind) -> ClaudeCodeCompatibleBackendConfig? {
        compatibleBackendID(for: agentKind).map { ClaudeCodeCompatibleBackendStore.shared.config(for: $0).normalized }
    }

    private static func noModelRawValue(for id: ClaudeCodeCompatibleBackendID) -> String {
        ClaudeCompatibleProviderRuntimeBridge.noModelRawValue(for: id)
    }

    static func normalizedRawModel(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Base model raw values (lowercased) that support the XHigh effort tier.
    private static let claudeXHighEligibleBaseRaws: Set<String> = [
        AgentModel.claudeFable.rawValue.lowercased(),
        AgentModel.claudeFable52.rawValue.lowercased(),
        AgentModel.claudeFable51.rawValue.lowercased(),
        AgentModel.claudeFable5.rawValue.lowercased(),
        AgentModel.claudeMythos51.rawValue.lowercased(),
        AgentModel.claudeSonnet55.rawValue.lowercased(),
        AgentModel.claudeSonnet5.rawValue.lowercased(),
        AgentModel.claudeOpus.rawValue.lowercased(),
        AgentModel.claudeOpus1m.rawValue.lowercased(),
        AgentModel.claudeOpus56.rawValue.lowercased(),
        AgentModel.claudeOpus55.rawValue.lowercased(),
        AgentModel.claudeOpus5.rawValue.lowercased(),
        AgentModel.claudeOpus48.rawValue.lowercased(),
        AgentModel.claudeOpus47.rawValue.lowercased(),
        AgentModel.claudeOpus46.rawValue.lowercased(),
        AgentModel.claudeOpus45.rawValue.lowercased()
    ]
}
