import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptSettingsCore

enum AgentModelCatalog {
    static func cursorEffortOption(_ option: AgentModelOption, configID: String, valueRaw: String) -> AgentModelOption? {
        guard let specifier = try? CursorAIModelCatalog.ModelSpecifier(raw: option.rawValue),
              let raw = specifier.replacing(configID: configID, valueRaw: valueRaw) else { return nil }
        return CursorAIModelCatalog.option(matching: raw)
    }

    static func cursorSelectionIsAvailable(_ raw: String) -> Bool {
        CursorAIModelCatalog.option(matching: raw) != nil
    }

    struct AvailabilityContext: Equatable {
        let claudeCodeAvailable: Bool
        let codexAvailable: Bool
        let openCodeAvailable: Bool
        let cursorAvailable: Bool
        let grokBuildAvailable: Bool
        let antigravityAvailable: Bool
        let antigravityCLIAvailable: Bool
        let devinAvailable: Bool
        let zaiConfigured: Bool
        let kimiConfigured: Bool
        let customClaudeCompatibleConfigured: Bool

        static let none = AvailabilityContext(
            claudeCodeAvailable: false,
            codexAvailable: false,
            openCodeAvailable: false,
            cursorAvailable: false,
            grokBuildAvailable: false,
            antigravityAvailable: false,
            devinAvailable: false,
            zaiConfigured: false,
            kimiConfigured: false,
            customClaudeCompatibleConfigured: false
        )

        func filteredForRecommendationProviders(_ providers: Set<RecommendationProviderKind>) -> AvailabilityContext {
            AvailabilityContext(
                claudeCodeAvailable: claudeCodeAvailable && providers.contains(.claudeCode),
                codexAvailable: codexAvailable && providers.contains(.codex),
                openCodeAvailable: false,
                cursorAvailable: cursorAvailable && providers.contains(.cursor),
                grokBuildAvailable: grokBuildAvailable && providers.contains(.grokBuild),
                antigravityAvailable: antigravityAvailable && providers.contains(.antigravity),
                antigravityCLIAvailable: antigravityCLIAvailable && providers.contains(.antigravity),
                devinAvailable: false,
                zaiConfigured: zaiConfigured && providers.contains(.claudeCode),
                kimiConfigured: kimiConfigured && providers.contains(.claudeCode),
                customClaudeCompatibleConfigured: customClaudeCompatibleConfigured && providers.contains(.claudeCode)
            )
        }

        static var current: AvailabilityContext {
            let store = ClaudeCodeCompatibleBackendStore.shared
            return AvailabilityContext(
                claudeCodeAvailable: true,
                codexAvailable: true,
                openCodeAvailable: true,
                cursorAvailable: false,
                grokBuildAvailable: false,
                antigravityAvailable: AntigravityCLILocator.isRuntimeInstalled(),
                antigravityCLIAvailable: AntigravityCLILocator.installedCommand() != nil,
                devinAvailable: DevinRuntimeLocator.isInstalledSync(),
                zaiConfigured: backendIsAvailable(.glmZAI, store: store),
                kimiConfigured: backendIsAvailable(.kimi, store: store),
                customClaudeCompatibleConfigured: backendIsAvailable(.custom, store: store)
            )
        }

        init(
            claudeCodeAvailable: Bool = true,
            codexAvailable: Bool = true,
            openCodeAvailable: Bool = true,
            cursorAvailable: Bool = false,
            grokBuildAvailable: Bool = false,
            antigravityAvailable: Bool = false,
            antigravityCLIAvailable: Bool = false,
            devinAvailable: Bool = false,
            zaiConfigured: Bool = false,
            kimiConfigured: Bool = false,
            customClaudeCompatibleConfigured: Bool = false
        ) {
            self.claudeCodeAvailable = claudeCodeAvailable
            self.codexAvailable = codexAvailable
            self.openCodeAvailable = openCodeAvailable
            self.cursorAvailable = cursorAvailable
            self.grokBuildAvailable = grokBuildAvailable
            self.antigravityAvailable = antigravityAvailable || antigravityCLIAvailable
            self.antigravityCLIAvailable = antigravityCLIAvailable
            self.devinAvailable = devinAvailable
            self.zaiConfigured = zaiConfigured
            self.kimiConfigured = kimiConfigured
            self.customClaudeCompatibleConfigured = customClaudeCompatibleConfigured
        }

        func isCompatibleBackendConfigured(_ id: ClaudeCodeCompatibleBackendID) -> Bool {
            switch id {
            case .glmZAI:
                zaiConfigured
            case .kimi:
                kimiConfigured
            case .custom:
                customClaudeCompatibleConfigured
            }
        }

        func assumingAvailable(_ agentKind: AgentProviderKind) -> AvailabilityContext {
            AvailabilityContext(
                claudeCodeAvailable: claudeCodeAvailable || agentKind == .claudeCode,
                codexAvailable: codexAvailable || agentKind == .codexExec,
                openCodeAvailable: openCodeAvailable || agentKind == .openCode,
                cursorAvailable: cursorAvailable || agentKind == .cursor,
                grokBuildAvailable: grokBuildAvailable || agentKind == .grokBuild,
                antigravityAvailable: antigravityAvailable || agentKind == .antigravity,
                antigravityCLIAvailable: antigravityCLIAvailable,
                devinAvailable: devinAvailable || agentKind == .devin,
                zaiConfigured: zaiConfigured || agentKind == .claudeCodeGLM,
                kimiConfigured: kimiConfigured || agentKind == .kimiCode,
                customClaudeCompatibleConfigured: customClaudeCompatibleConfigured || agentKind == .customClaudeCompatible
            )
        }
    }

    enum AgentSelectionSurface: Equatable {
        case general
        case headless
        case contextBuilder

        var operation: AgentOperationEligibility.AgentOperation {
            switch self {
            case .general: .subAgent
            case .headless: .headlessExplore
            case .contextBuilder: .contextBuilder
            }
        }

        func allows(_ agentKind: AgentProviderKind) -> Bool {
            operation.supports(agentKind)
        }

        func usesStandaloneAntigravity(for agentKind: AgentProviderKind) -> Bool {
            self == .contextBuilder && agentKind == .antigravity
        }

        func canonicalStandaloneModelRaw(_ rawModel: String, for agentKind: AgentProviderKind) -> String {
            let runtimeDefault = AgentModel.defaultModel.rawValue
            guard usesStandaloneAntigravity(for: agentKind),
                  rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
                  .caseInsensitiveCompare(runtimeDefault) == .orderedSame
            else { return rawModel }
            return runtimeDefault
        }

        func eligibility(for agentKind: AgentProviderKind, availability: AvailabilityContext) -> AgentOperationEligibility {
            let available = usesStandaloneAntigravity(for: agentKind)
                ? availability.antigravityCLIAvailable
                : AgentModelCatalog.isAgentAvailable(agentKind, availability: availability)
            return operation.eligibility(for: agentKind, available: available)
        }
    }

    typealias NormalizedAgentSelection = AgentNormalizedSelection

    struct CodexMenuGroup: Identifiable, Hashable {
        let baseModelID: String
        let displayName: String
        let options: [AgentModelOption]

        var id: String {
            baseModelID.lowercased()
        }
    }

    struct CodexMenu: Hashable {
        let defaultOption: AgentModelOption?
        let groups: [CodexMenuGroup]
    }

    struct ClaudeMenuGroup: Identifiable, Hashable {
        let baseModelRaw: String
        let displayName: String
        let options: [AgentModelOption]
        let rendersAsSubmenu: Bool

        var id: String {
            baseModelRaw.lowercased()
        }
    }

    struct ClaudeMenu: Hashable {
        let defaultOption: AgentModelOption?
        let groups: [ClaudeMenuGroup]
    }

    struct OpenCodeMenuOption: Identifiable, Hashable {
        let option: AgentModelOption
        let displayName: String
        let variantDisplayName: String?
        let isBaseOption: Bool

        var id: String {
            option.rawValue
        }
    }

    struct OpenCodeMenuGroup: Identifiable, Hashable {
        let providerID: String?
        let providerDisplayName: String?
        let baseModelID: String
        let displayName: String
        let modelDisplayName: String
        let options: [OpenCodeMenuOption]
        let rendersAsSubmenu: Bool
        let sortIndex: Int

        var id: String {
            let providerKey = providerID?.lowercased() ?? "_root"
            return "\(providerKey)/\(baseModelID.lowercased())"
        }
    }

    struct OpenCodeProviderMenuGroup: Identifiable, Hashable {
        let providerID: String?
        let displayName: String
        let groups: [OpenCodeMenuGroup]
        let rendersAsSubmenu: Bool
        let sortIndex: Int

        var id: String {
            providerID?.lowercased() ?? "_root"
        }
    }

    struct OpenCodeMenu: Hashable {
        let providerGroups: [OpenCodeProviderMenuGroup]
        let groups: [OpenCodeMenuGroup]
    }

    static let supportedCLIProviderAgents: [AgentProviderKind] = [
        .codexExec,
        .claudeCode,
        .openCode,
        .cursor,
        .grokBuild,
        .antigravity
    ]

    static func selectableAgents(
        availability: AvailabilityContext = .current,
        surface: AgentSelectionSurface = .general
    ) -> [AgentProviderKind] {
        [.codexExec, .claudeCode, .openCode, .cursor, .grokBuild, .antigravity, .devin, .claudeCodeGLM, .kimiCode, .customClaudeCompatible]
            .filter { surface.eligibility(for: $0, availability: availability).isEligible }
    }

    static func hasUnconfiguredSupportedCLIProviders(
        availableAgents: [AgentProviderKind]
    ) -> Bool {
        let available = Set(availableAgents)
        return supportedCLIProviderAgents.contains { !available.contains($0) }
    }

    static func isAgentAvailable(
        _ agentKind: AgentProviderKind,
        availability: AvailabilityContext = .current
    ) -> Bool {
        switch agentKind {
        case .claudeCodeGLM:
            availability.zaiConfigured
        case .kimiCode:
            availability.kimiConfigured
        case .customClaudeCompatible:
            availability.customClaudeCompatibleConfigured
        case .claudeCode:
            availability.claudeCodeAvailable
        case .codexExec:
            availability.codexAvailable
        case .openCode:
            availability.openCodeAvailable
        case .cursor:
            availability.cursorAvailable
        case .grokBuild:
            availability.grokBuildAvailable
        case .antigravity:
            availability.antigravityAvailable
        case .devin:
            availability.devinAvailable
        }
    }

    static func defaultModelRaw(
        for agentKind: AgentProviderKind,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        surface: AgentSelectionSurface = .general
    ) -> String {
        _ = codexDynamicModels
        // Context Builder launches the standalone CLI, whose default can differ from the
        // shared catalog loaded by the managed runtime.
        if surface.usesStandaloneAntigravity(for: agentKind) {
            return AgentModel.defaultModel.rawValue
        }
        if agentKind == .cursor {
            return AgentModel.cursorAuto.rawValue
        }
        if agentKind == .grokBuild {
            // Grok's default follows its own configuration.
            return AgentModel.defaultModel.rawValue
        }
        if agentKind == .antigravity || agentKind == .devin {
            return resolvedACPDiscoveredModels(for: agentKind)?.preferredModelRaw ?? ""
        }
        if isAgentAvailable(agentKind, availability: availability),
           let preferredModelRaw = resolvedACPDiscoveredModels(for: agentKind)?.preferredModelRaw
        {
            return preferredModelRaw
        }
        switch agentKind {
        case .cursor:
            return AgentModel.cursorAuto.rawValue
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            return ClaudeCompatibleModelCatalogAdapter.defaultModelRaw(for: agentKind, availability: availability)
                ?? AgentModel.defaultModel.rawValue
        case .codexExec, .openCode, .grokBuild:
            return AgentModel.defaultModel.rawValue
        case .antigravity, .devin:
            return ""
        }
    }

    static func normalizeSelection(
        agentRaw: String?,
        modelRaw: String?,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        preserveUnavailableAgent: Bool = false,
        surface: AgentSelectionSurface = .general
    ) -> NormalizedAgentSelection {
        let parsedAgent = normalizedAgentKind(agentRaw)
        var agent = parsedAgent ?? .claudeCode
        var candidateModelRaw = ClaudeCompatibleModelCatalogAdapter.normalizedRawModel(modelRaw)
        var effectiveAvailability = availability

        if agent == .claudeCodeGLM {
            candidateModelRaw = ClaudeCompatibleModelCatalogAdapter.canonicalClaudeGLMModelRaw(candidateModelRaw)
        } else if isCompatibleBackendAgent(agent) {
            candidateModelRaw = ClaudeCompatibleModelCatalogAdapter.canonicalCompatibleBackendModelRaw(candidateModelRaw, for: agent)
        }

        if !surface.eligibility(for: agent, availability: availability).isEligible {
            if preserveUnavailableAgent, parsedAgent != nil, surface.allows(agent) {
                effectiveAvailability = availability.assumingAvailable(agent)
            } else {
                agent = selectableAgents(availability: availability, surface: surface).first ?? .claudeCode
                candidateModelRaw = nil
            }
        }

        let fallbackModelRaw = defaultModelRaw(
            for: agent,
            availability: effectiveAvailability,
            codexDynamicModels: codexDynamicModels,
            surface: surface
        )
        let requestedModelRaw = surface.canonicalStandaloneModelRaw(candidateModelRaw ?? fallbackModelRaw, for: agent)
        let resolvedModelRaw = canonicalModelRaw(requestedModelRaw, for: agent)
        let finalModelRaw = isValid(
            rawModel: resolvedModelRaw,
            for: agent,
            availability: effectiveAvailability,
            codexDynamicModels: codexDynamicModels,
            surface: surface
        )
            ? resolvedModelRaw
            : fallbackModelRaw

        return NormalizedAgentSelection(agent: agent, modelRaw: finalModelRaw)
    }

    static func normalizePersistedSelection(
        agentRaw: String?,
        modelRaw: String?,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        surface: AgentSelectionSurface = .general
    ) -> NormalizedAgentSelection {
        normalizeSelection(
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            availability: availability,
            codexDynamicModels: codexDynamicModels,
            preserveUnavailableAgent: true,
            surface: surface
        )
    }

    /// Producing canonical options also refreshes the memory-only admission index. Capture its
    /// generation before reading provider snapshots so a concurrent invalidation defeats old work.
    /// Window-local Codex overrides are picker projections, not the list_agents catalogue.
    static func options(
        for agentKind: AgentProviderKind,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        includeClaudeEffortVariants: Bool = true,
        surface: AgentSelectionSurface = .general
    ) -> [AgentModelOption] {
        guard surface.eligibility(for: agentKind, availability: availability).isEligible else { return [] }
        let generation = AgentModelCatalogRuntime.shared.productionGeneration(for: agentKind)
        let result = uncachedOptions(
            for: agentKind, availability: availability, codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
        if includeClaudeEffortVariants, agentKind != .codexExec || codexDynamicModels == nil {
            AgentModelCatalogRuntime.shared.record(result, for: agentKind, generation: generation)
        }
        if surface.usesStandaloneAntigravity(for: agentKind) {
            let runtimeDefault = staticOption(.defaultModel, for: agentKind)
            return [runtimeDefault] + result.filter { $0.rawValue.caseInsensitiveCompare(runtimeDefault.rawValue) != .orderedSame }
        }
        return result
    }

    static func uncachedOptions(
        for agentKind: AgentProviderKind,
        availability: AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]?,
        includeClaudeEffortVariants: Bool
    ) -> [AgentModelOption] {
        if agentKind == .cursor {
            return CursorAIModelCatalog.options
        }
        if agentKind == .devin {
            return DevinModelCatalog(snapshot: resolvedACPDiscoveredModels(for: .devin)).entries.map(\.option)
        }
        if agentKind == .antigravity {
            return resolvedACPDiscoveredModels(for: agentKind)?.options ?? []
        }
        if agentKind == .grokBuild {
            let fallback = staticOption(.defaultModel, for: .grokBuild)
            guard let discoveredOptions = resolvedACPDiscoveredModels(for: agentKind)?.options,
                  !discoveredOptions.isEmpty
            else {
                return [fallback]
            }
            let discoveredWithoutDefault = discoveredOptions.filter {
                $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
            }
            return [fallback] + discoveredWithoutDefault
        }
        if let discoveredOptions = resolvedACPDiscoveredModels(for: agentKind)?.options,
           !discoveredOptions.isEmpty
        {
            return discoveredOptions
        }
        switch agentKind {
        case .codexExec:
            let staticOptions = AgentModel.modelsForAgent(agentKind).map { staticOption($0, for: agentKind) }
            return AgentModelCatalogRuntime.shared.codexRegistry.resolvedOptions(
                staticOptions: staticOptions,
                preferredLiveModels: codexDynamicModels
            )
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            return ClaudeCompatibleModelCatalogAdapter.options(
                for: agentKind,
                availability: availability,
                includeClaudeEffortVariants: includeClaudeEffortVariants
            ) ?? []
        case .openCode, .cursor, .grokBuild:
            return AgentModel.modelsForAgent(agentKind)
                .filter { isAvailable($0, for: agentKind, availability: availability) }
                .map { staticOption($0, for: agentKind) }
        case .antigravity, .devin:
            return []
        }
    }

    static func isValid(
        rawModel: String,
        for agentKind: AgentProviderKind,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        surface: AgentSelectionSurface = .general
    ) -> Bool {
        _ = codexDynamicModels
        guard surface.eligibility(for: agentKind, availability: availability).isEligible else { return false }
        let normalized = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        if agentKind == .cursor {
            return CursorAIModelCatalog.contains(modelRaw: normalized)
        }
        if agentKind == .grokBuild || surface.usesStandaloneAntigravity(for: agentKind),
           normalized.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        {
            return true
        }
        if agentKind == .devin {
            return DevinModelCatalog(snapshot: resolvedACPDiscoveredModels(for: .devin)).entry(matching: normalized) != nil
        }
        if agentKind == .antigravity {
            return resolvedACPDiscoveredModels(for: agentKind)?.contains(rawModel: normalized) == true
        }
        if let discoveredModels = resolvedACPDiscoveredModels(for: agentKind) {
            return discoveredModels.contains(rawModel: normalized)
        }
        if agentKind.usesClaudeTooling,
           let isValid = ClaudeCompatibleModelCatalogAdapter.isValid(
               rawModel: normalized,
               for: agentKind,
               availability: availability
           )
        {
            return isValid
        }
        if agentKind == .codexExec {
            return true
        }
        guard let known = AgentModel.resolvedModel(forRaw: normalized, agentKind: agentKind) else { return false }
        guard known.isValidFor(agentKind) else { return false }
        return isAvailable(known, for: agentKind, availability: availability)
    }

    static func displayName(
        for rawModel: String,
        agentKind: AgentProviderKind,
        availability: AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        defaults: UserDefaults = .standard,
        includeEffortSuffix: Bool = true
    ) -> String {
        let normalized = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveRaw = normalized.isEmpty
            ? defaultModelRaw(for: agentKind, availability: availability, codexDynamicModels: codexDynamicModels)
            : normalized

        func baseDisplayName(for raw: String) -> String {
            if agentKind == .claudeCode, let name = ClaudeDiscoveredModelStore.current.models.displayName(forBaseModelRaw: raw) {
                return name
            }
            if let compatibleDisplayName = ClaudeCompatibleModelCatalogAdapter.compatibleBackendDisplayName(forRequestedModelRaw: raw, agentKind: agentKind) {
                return compatibleDisplayName
            }
            if let discoveredOption = resolvedACPDiscoveredModels(for: agentKind)?.option(matching: raw) {
                return discoveredOption.displayName
            }
            if let option = options(for: agentKind, availability: availability, codexDynamicModels: codexDynamicModels)
                .first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame })
            {
                return option.displayName
            }
            if let resolved = AgentModel.resolvedModel(forRaw: raw, agentKind: agentKind) {
                return resolved.displayName
            }
            if let known = AgentModel(rawValue: raw) {
                return known.displayName
            }
            return raw
        }

        // The encoded effort is part of a Devin model's identity, so it is never dropped.
        if agentKind == .devin,
           let entry = DevinModelCatalog(snapshot: resolvedACPDiscoveredModels(for: .devin)).entry(matching: effectiveRaw)
        {
            return entry.option.displayName
        }

        if agentKind.usesClaudeTooling {
            let specifier = ClaudeModelSpecifier(raw: effectiveRaw)
            let baseRaw = specifier.baseModel ?? AgentModel.defaultModel.rawValue
            let baseName = baseDisplayName(for: baseRaw)
            if ClaudeCompatibleModelCatalogAdapter.compatibleBackendModelBehavior(for: agentKind) == .noModel {
                return baseName
            }
            guard includeEffortSuffix else { return baseName }
            if let effort = specifier.effortLevel {
                return "\(baseName) \(effort.displayName)"
            }
            let defaultRaw = defaultModelRaw(for: agentKind, availability: availability, codexDynamicModels: codexDynamicModels)
            let isStandardDefaultDisplay = defaults === UserDefaults.standard
                && effectiveRaw.caseInsensitiveCompare(defaultRaw) == .orderedSame
            guard !isStandardDefaultDisplay else { return baseName }
            if let storedEffort = ClaudeAgentToolPreferences.storedEffortLevel(
                forModelRaw: effectiveRaw,
                agentKind: agentKind,
                defaults: defaults,
                includeLegacyFallback: false
            ) {
                return "\(baseName) \(storedEffort.displayName)"
            }
            return baseName
        }

        if agentKind == .codexExec {
            let specifier = CodexModelSpecifier(raw: effectiveRaw)
            let baseSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: effectiveRaw)
            let baseName = codexBaseDisplayName(
                forModelSlug: baseSlug,
                rawModel: effectiveRaw,
                availability: availability,
                codexDynamicModels: codexDynamicModels
            )
            guard includeEffortSuffix else { return baseName }
            if let effort = specifier.reasoningEffort {
                return "\(baseName) \(effort.displayName)"
            }
            if let storedEffort = CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug(defaults: defaults)[baseSlug],
               codexEffort(storedEffort, isSupportedForModelRaw: effectiveRaw, availability: availability, codexDynamicModels: codexDynamicModels)
            {
                return "\(baseName) \(storedEffort.displayName)"
            }
            return baseName
        }

        return baseDisplayName(for: effectiveRaw)
    }

    static func openCodeMenu(for options: [AgentModelOption]) -> OpenCodeMenu {
        struct Entry {
            let option: AgentModelOption
            let providerID: String?
            let providerDisplayName: String?
            let baseModelID: String
            let groupDisplayName: String
            let modelDisplayName: String
            let variant: OpenCodeVariant?
            let index: Int
        }

        let entries = options.enumerated().map { index, option -> Entry in
            let normalized = normalizedOpenCodeVariant(option: option)
            return Entry(
                option: option,
                providerID: normalized.providerID,
                providerDisplayName: normalized.providerDisplayName,
                baseModelID: normalized.baseModelID,
                groupDisplayName: normalized.baseDisplayName,
                modelDisplayName: normalized.modelDisplayName,
                variant: normalized.variant,
                index: index
            )
        }

        let groupedEntries = Dictionary(grouping: entries, by: { entry in
            let providerKey = entry.providerID?.lowercased() ?? "_root"
            return "\(providerKey)/\(entry.baseModelID.lowercased())"
        })
        let groups = groupedEntries.values.compactMap { groupEntries -> OpenCodeMenuGroup? in
            guard let representative = groupEntries.min(by: { $0.index < $1.index }) else { return nil }
            let containsVariant = groupEntries.contains { $0.variant != nil }
            let rendersAsSubmenu = containsVariant || groupEntries.count > 1
            let sortedEntries = groupEntries.sorted { lhs, rhs in
                let leftRank = openCodeVariantSortRank(lhs.variant)
                let rightRank = openCodeVariantSortRank(rhs.variant)
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                if lhs.option.isProviderDefault != rhs.option.isProviderDefault {
                    return lhs.option.isProviderDefault && !rhs.option.isProviderDefault
                }
                return lhs.index < rhs.index
            }
            let menuOptions = sortedEntries.map { entry in
                let variantDisplayName = entry.variant?.displayName
                let displayName: String = if rendersAsSubmenu {
                    variantDisplayName ?? "Default"
                } else {
                    entry.providerID == nil ? entry.option.displayName : entry.modelDisplayName
                }
                return OpenCodeMenuOption(
                    option: entry.option,
                    displayName: displayName,
                    variantDisplayName: variantDisplayName,
                    isBaseOption: entry.variant == nil
                )
            }
            return OpenCodeMenuGroup(
                providerID: representative.providerID,
                providerDisplayName: representative.providerDisplayName,
                baseModelID: representative.baseModelID,
                displayName: representative.groupDisplayName,
                modelDisplayName: representative.modelDisplayName,
                options: menuOptions,
                rendersAsSubmenu: rendersAsSubmenu,
                sortIndex: representative.index
            )
        }.sorted { lhs, rhs in
            if lhs.sortIndex != rhs.sortIndex {
                return lhs.sortIndex < rhs.sortIndex
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        let groupedProviderGroups = Dictionary(grouping: groups, by: { $0.providerID?.lowercased() ?? "_root" })
        let providerGroups = groupedProviderGroups.values.compactMap { groups -> OpenCodeProviderMenuGroup? in
            guard let representative = groups.min(by: { $0.sortIndex < $1.sortIndex }) else { return nil }
            let sortedGroups = groups.sorted { lhs, rhs in
                if lhs.sortIndex != rhs.sortIndex {
                    return lhs.sortIndex < rhs.sortIndex
                }
                return lhs.modelDisplayName.localizedCaseInsensitiveCompare(rhs.modelDisplayName) == .orderedAscending
            }
            return OpenCodeProviderMenuGroup(
                providerID: representative.providerID,
                displayName: representative.providerDisplayName ?? "OpenCode",
                groups: sortedGroups,
                rendersAsSubmenu: representative.providerID != nil,
                sortIndex: representative.sortIndex
            )
        }.sorted { lhs, rhs in
            if lhs.sortIndex != rhs.sortIndex {
                return lhs.sortIndex < rhs.sortIndex
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return OpenCodeMenu(providerGroups: providerGroups, groups: groups)
    }

    static func codexMenu(for options: [AgentModelOption]) -> CodexMenu {
        let defaultOption = options.first { $0.isPlaceholderDefault }
        let modelOptions = options.filter { !$0.isPlaceholderDefault }
        guard !modelOptions.isEmpty else {
            return CodexMenu(defaultOption: defaultOption, groups: [])
        }

        struct Entry {
            let option: AgentModelOption
            let baseModelID: String
            let groupDisplayName: String
            let reasoningEffort: CodexReasoningEffort?
        }

        func effortFromDisplayName(_ displayName: String) -> CodexReasoningEffort? {
            guard let suffix = displayName.split(separator: " ").last else { return nil }
            return CodexReasoningEffort.parse(String(suffix))
        }

        func stripEffortSuffix(_ label: String) -> String {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return trimmed }
            var tokens = trimmed.split(separator: " ").map(String.init)
            guard let last = tokens.last,
                  CodexReasoningEffort.parse(last) != nil
            else {
                return trimmed
            }
            tokens.removeLast()
            return tokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func humanizeCodexBaseModel(_ raw: String) -> String {
            let normalized = raw
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "/", with: " ")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { return raw }

            var output = normalized
                .split(separator: " ")
                .map { token -> String in
                    let lower = token.lowercased()
                    if lower == "gpt" { return "GPT" }
                    if lower == "codex" { return "Codex" }
                    if lower == "xhigh" { return "XHigh" }
                    if lower.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil {
                        return String(token)
                    }
                    return lower.capitalized
                }
                .joined(separator: " ")
            output = output.replacingOccurrences(
                of: "(?i)\\bGPT ([0-9]+(?:\\.[0-9]+)*)\\b",
                with: "GPT-$1",
                options: .regularExpression
            )
            return output
        }

        func rank(for effort: CodexReasoningEffort?) -> Int {
            guard let effort else { return -1 }
            return CodexReasoningEffort.displayOrder.firstIndex(of: effort) ?? Int.max
        }

        func displayNameForBaseModel(
            baseModelID: String,
            fallbackDisplayName: String
        ) -> String {
            let specifier = CodexModelSpecifier(raw: baseModelID)
            guard let serviceTier = specifier.serviceTier,
                  let baseModel = specifier.baseModel
            else {
                let fallbackBaseDisplayName = stripEffortSuffix(fallbackDisplayName)
                return AIModel.codexBaseDisplayName(
                    for: baseModelID,
                    fallbackDisplayName: fallbackBaseDisplayName
                )
            }

            let fallbackBaseDisplayName = stripEffortSuffix(fallbackDisplayName)
            let loweredFallback = fallbackBaseDisplayName.lowercased()
            if loweredFallback.hasSuffix(" \(serviceTier)") || loweredFallback.hasSuffix("-\(serviceTier)") {
                return fallbackBaseDisplayName
            }

            let baseDisplayName = AIModel.codexBaseDisplayName(
                for: baseModel,
                fallbackDisplayName: fallbackBaseDisplayName
            )
            if serviceTier == CodexServiceTierVariantCatalog.fastServiceTier {
                return "\(baseDisplayName) Fast"
            }
            return "\(baseDisplayName) \(serviceTier.capitalized)"
        }

        let entries = modelOptions.map { option -> Entry in
            let specifier = CodexModelSpecifier(raw: option.rawValue)
            let normalizedRaw = option.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseModelID = CodexServiceTierVariantCatalog.serviceTierAwareBaseID(for: normalizedRaw)
            let reasoningEffort = specifier.reasoningEffort ?? effortFromDisplayName(option.displayName)
            let groupDisplayName = displayNameForBaseModel(
                baseModelID: baseModelID,
                fallbackDisplayName: option.displayName
            )
            return Entry(
                option: option,
                baseModelID: baseModelID,
                groupDisplayName: groupDisplayName,
                reasoningEffort: reasoningEffort
            )
        }

        let groupedEntries = Dictionary(grouping: entries, by: { $0.baseModelID.lowercased() })

        let groups = groupedEntries.compactMap { _, groupEntries -> CodexMenuGroup? in
            guard let representative = groupEntries.first else { return nil }
            let sortedOptions = groupEntries.sorted { lhs, rhs in
                let leftRank = rank(for: lhs.reasoningEffort)
                let rightRank = rank(for: rhs.reasoningEffort)
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                if lhs.option.isProviderDefault != rhs.option.isProviderDefault {
                    return lhs.option.isProviderDefault && !rhs.option.isProviderDefault
                }
                let displayComparison = ModelPickerStringOrdering.compare(
                    lhs.option.displayName,
                    rhs.option.displayName,
                    caseInsensitiveASCII: true
                )
                if displayComparison != .orderedSame {
                    return displayComparison == .orderedAscending
                }
                return ModelPickerStringOrdering.precedes(lhs.option.rawValue, rhs.option.rawValue)
            }

            return CodexMenuGroup(
                baseModelID: representative.baseModelID,
                displayName: representative.groupDisplayName,
                options: sortedOptions.map(\.option)
            )
        }.sorted { lhs, rhs in
            if AIModel.codexBaseModelPrecedes(lhs.baseModelID, rhs.baseModelID) { return true }
            if AIModel.codexBaseModelPrecedes(rhs.baseModelID, lhs.baseModelID) { return false }
            let displayComparison = ModelPickerStringOrdering.compare(
                lhs.displayName,
                rhs.displayName,
                caseInsensitiveASCII: true
            )
            if displayComparison != .orderedSame {
                return displayComparison == .orderedAscending
            }
            return ModelPickerStringOrdering.precedes(lhs.baseModelID, rhs.baseModelID)
        }

        return CodexMenu(defaultOption: defaultOption, groups: groups)
    }

    static func claudeMenu(for options: [AgentModelOption], agentKind: AgentProviderKind? = nil) -> ClaudeMenu {
        let defaultOption = options.first { $0.isPlaceholderDefault }
        let modelOptions = options.filter { !$0.isPlaceholderDefault }
        guard !modelOptions.isEmpty else {
            return ClaudeMenu(defaultOption: defaultOption, groups: [])
        }

        struct Entry {
            let option: AgentModelOption
            let baseModelRaw: String
            let groupDisplayName: String
            let effort: ClaudeCodeEffortLevel
            let index: Int
        }

        var entries: [Entry] = []
        for (index, option) in modelOptions.enumerated() {
            let specifier = ClaudeModelSpecifier(raw: option.rawValue)
            guard let baseModel = specifier.baseModel else { continue }
            if let effort = specifier.effortLevel {
                guard claudeEffort(effort, isSupportedForBaseModelRaw: baseModel, agentKind: agentKind) else { continue }
                entries.append(Entry(
                    option: option,
                    baseModelRaw: baseModel,
                    groupDisplayName: strippedClaudeEffortSuffix(from: option.displayName),
                    effort: effort,
                    index: index
                ))
            } else {
                let supportedEfforts = supportedClaudeEfforts(forBaseModelRaw: baseModel, agentKind: agentKind)
                guard !supportedEfforts.isEmpty else {
                    entries.append(Entry(
                        option: option,
                        baseModelRaw: baseModel,
                        groupDisplayName: option.displayName,
                        effort: .high,
                        index: index
                    ))
                    continue
                }
                for effort in supportedEfforts {
                    let synthesizedOption = AgentModelOption(
                        rawValue: ClaudeModelSpecifier.encodedRaw(baseModelRaw: baseModel, effort: effort),
                        displayName: "\(option.displayName) \(effort.displayName)",
                        description: option.description,
                        isPlaceholderDefault: false,
                        isProviderDefault: false
                    )
                    entries.append(Entry(
                        option: synthesizedOption,
                        baseModelRaw: baseModel,
                        groupDisplayName: option.displayName,
                        effort: effort,
                        index: index
                    ))
                }
            }
        }

        let groupedEntries = Dictionary(grouping: entries, by: { $0.baseModelRaw.lowercased() })
        let groups = groupedEntries.compactMap { _, groupEntries -> ClaudeMenuGroup? in
            guard let representative = groupEntries.min(by: { $0.index < $1.index }) else { return nil }
            var seenRawValues: Set<String> = []
            let sortedOptions = groupEntries
                .sorted { lhs, rhs in
                    let leftRank = claudeEffortSortRank(lhs.effort)
                    let rightRank = claudeEffortSortRank(rhs.effort)
                    if leftRank != rightRank {
                        return leftRank < rightRank
                    }
                    return lhs.index < rhs.index
                }
                .compactMap { entry -> AgentModelOption? in
                    let key = entry.option.rawValue.lowercased()
                    guard seenRawValues.insert(key).inserted else { return nil }
                    return entry.option
                }

            return ClaudeMenuGroup(
                baseModelRaw: representative.baseModelRaw,
                displayName: representative.groupDisplayName,
                options: sortedOptions,
                rendersAsSubmenu: shouldRenderClaudeGroupAsSubmenu(sortedOptions)
            )
        }.sorted { lhs, rhs in
            let leftIndex = entries.first { $0.baseModelRaw.caseInsensitiveCompare(lhs.baseModelRaw) == .orderedSame }?.index ?? Int.max
            let rightIndex = entries.first { $0.baseModelRaw.caseInsensitiveCompare(rhs.baseModelRaw) == .orderedSame }?.index ?? Int.max
            if leftIndex != rightIndex {
                return leftIndex < rightIndex
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return ClaudeMenu(defaultOption: defaultOption, groups: groups)
    }

    static func shouldRenderClaudeGroupAsSubmenu(_ options: [AgentModelOption]) -> Bool {
        guard options.count == 1,
              let only = options.first else { return true }
        return ClaudeModelSpecifier(raw: only.rawValue).effortLevel != nil
    }

    static func modelOptionIsSelected(
        optionRaw: String,
        selectedRaw: String,
        agentKind: AgentProviderKind,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let option = optionRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = selectedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !option.isEmpty, !selected.isEmpty else { return false }
        if option.caseInsensitiveCompare(selected) == .orderedSame {
            return true
        }

        if agentKind == .codexExec {
            let optionSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: option)
            let selectedSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: selected)
            guard optionSlug.caseInsensitiveCompare(selectedSlug) == .orderedSame else { return false }
            let optionEffort = CodexModelSpecifier(raw: option).reasoningEffort
            let selectedEffort = CodexModelSpecifier(raw: selected).reasoningEffort
                ?? CodexAgentToolPreferences.lastUsedReasoningEffort(forModelRaw: selected, defaults: defaults)
            if let optionEffort {
                return optionEffort == selectedEffort
            }
            return selectedEffort == nil
        }

        guard agentKind.usesClaudeTooling else { return false }

        let optionSpecifier = ClaudeModelSpecifier(raw: option)
        let selectedSpecifier = ClaudeModelSpecifier(raw: selected)
        guard let selectedBase = selectedSpecifier.baseModel else {
            return optionSpecifier.baseModel == nil
                && selectedSpecifier.effortLevel == optionSpecifier.effortLevel
        }
        guard let optionBase = optionSpecifier.baseModel else { return false }
        let selectedBaseKey = claudeBaseModelKey(selectedBase, agentKind: agentKind)
        let optionBaseKey = claudeBaseModelKey(optionBase, agentKind: agentKind)
        guard selectedBaseKey.caseInsensitiveCompare(optionBaseKey) == .orderedSame else { return false }
        if optionSpecifier.effortLevel == nil,
           selectedSpecifier.effortLevel != nil
        {
            return true
        }
        guard selectedSpecifier.effortLevel == nil,
              let optionEffort = optionSpecifier.effortLevel
        else {
            return false
        }
        return optionEffort == ClaudeAgentToolPreferences.effortLevel(
            forModelRaw: selected,
            agentKind: agentKind,
            defaults: defaults
        )
    }
}
