import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider

enum ClaudeCodeAIModelCatalog {
    static let rawPrefix = "claude_code__"
    static let compatibleBackendSpecifierPrefix = "compatible:"

    struct CompatibleBackendModelDescriptor: Hashable {
        let backendID: ClaudeCodeCompatibleBackendID
        let requestedModelRaw: String?
        let groupDisplayName: String
        let optionDisplayName: String
        let modelDisplayName: String
    }

    private struct ModelDefinition: Hashable {
        let runtimeModelRaw: String
        let displayName: String
        let supportedEfforts: [ClaudeCodeEffortLevel]
    }

    private static let pickerEffortOrder: [ClaudeCodeEffortLevel] = [
        .low, .medium, .high, .xhigh, .max
    ]

    private static let modelDefinitions: [ModelDefinition] = [
        ModelDefinition(runtimeModelRaw: "fable", displayName: "Fable Latest", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-fable-5-2", displayName: "Fable 5.2", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-fable-5-1", displayName: "Fable 5.1", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-fable-5", displayName: "Fable 5", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        // Restricted-access tier; listed for entitled accounts but never used as a default.
        ModelDefinition(runtimeModelRaw: "claude-mythos-5-1", displayName: "Mythos 5.1 (Restricted)", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "opus[1m]", displayName: "Opus Latest (1M)", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "opus", displayName: "Opus Latest", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-5-6", displayName: "Opus 5.6", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-5-5", displayName: "Opus 5.5", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-5", displayName: "Opus 5", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-4-8", displayName: "Opus 4.8", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-4-7", displayName: "Opus 4.7", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-4-6", displayName: "Opus 4.6", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-opus-4-5-20251101", displayName: "Opus 4.5", supportedEfforts: []),
        ModelDefinition(runtimeModelRaw: "sonnet[1m]", displayName: "Sonnet Latest (1M)", supportedEfforts: [.low, .medium, .high]),
        ModelDefinition(runtimeModelRaw: "sonnet", displayName: "Sonnet Latest", supportedEfforts: [.low, .medium, .high]),
        ModelDefinition(runtimeModelRaw: "claude-sonnet-5-5", displayName: "Sonnet 5.5", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-sonnet-5", displayName: "Sonnet 5", supportedEfforts: [.low, .medium, .high, .xhigh, .max]),
        ModelDefinition(runtimeModelRaw: "claude-sonnet-4-6", displayName: "Sonnet 4.6", supportedEfforts: [.low, .medium, .high]),
        ModelDefinition(runtimeModelRaw: "claude-sonnet-4-5-20250929", displayName: "Sonnet 4.5", supportedEfforts: []),
        ModelDefinition(runtimeModelRaw: "haiku", displayName: "Haiku Latest", supportedEfforts: []),
        ModelDefinition(runtimeModelRaw: "claude-haiku-4-5-20251001", displayName: "Haiku 4.5", supportedEfforts: [])
    ]

    private static var discoveredDefinitions: [ModelDefinition] {
        ClaudeDiscoveredModelStore.current.models.entries.map {
            ModelDefinition(runtimeModelRaw: $0.id, displayName: $0.displayName, supportedEfforts: $0.efforts)
        }
    }

    private static func displayName(of definition: ModelDefinition) -> String {
        ClaudeDiscoveredModelStore.current.models.labeled(definition.displayName, alias: definition.runtimeModelRaw)
    }

    static func normalizedSpecifier(_ specifier: String) -> String {
        normalizedClaudeCodeModelIdentitySpecifier(specifier)
    }

    static func runtimeSpecifierRaw(for model: AIModel) -> String? {
        switch model {
        case .claudeCode:
            nil
        case .claudeCodeSonnet:
            "sonnet"
        case .claudeCodeHaiku:
            "haiku"
        case .claudeCodeOpus:
            "opus"
        case let .claudeCodeModel(specifier):
            normalizedSpecifier(specifier)
        default:
            nil
        }
    }

    static func validatedModel(specifier rawSpecifier: String) -> AIModel? {
        let normalized = normalizedSpecifier(rawSpecifier)
        if compatibleBackendDescriptor(specifier: normalized) != nil {
            return .claudeCodeModel(specifier: normalized)
        }
        let parsed = ClaudeModelSpecifier(raw: normalized)
        if normalized.contains(":"), parsed.explicitEffortLevel == nil {
            return nil
        }
        guard let baseModel = parsed.baseModel else {
            return nil
        }
        guard let definition = definition(forBaseModelRaw: baseModel) else {
            if parsed.explicitEffortLevel == nil, ClaudeDiscoveredModels.isUnknownConcreteID(baseModel) {
                return .claudeCodeModel(specifier: baseModel)
            }
            return validatedAgentCatalogEffortModel(specifier: normalized)
        }
        if let effort = parsed.explicitEffortLevel {
            if definition.supportedEfforts.contains(effort) {
                return .claudeCodeModel(specifier: encodedSpecifier(baseModelRaw: definition.runtimeModelRaw, effort: effort))
            }
            return validatedAgentCatalogEffortModel(specifier: normalized)
        }
        return legacyModel(forBaseModelRaw: definition.runtimeModelRaw)
            ?? .claudeCodeModel(specifier: definition.runtimeModelRaw)
    }

    static func validatedAgentCatalogEffortModel(specifier rawSpecifier: String) -> AIModel? {
        guard let canonical = canonicalAgentCatalogEffortSpecifier(rawSpecifier) else {
            return nil
        }
        guard AgentModelCatalog.isValid(
            rawModel: canonical,
            for: .claudeCode,
            availability: agentCatalogValidationAvailability
        ) else {
            return nil
        }
        return .claudeCodeModel(specifier: canonical)
    }

    static func displayName(for specifier: String) -> String {
        if let descriptor = compatibleBackendDescriptor(specifier: specifier) {
            return descriptor.modelDisplayName
        }
        let parsed = ClaudeModelSpecifier(raw: specifier)
        guard let definition = definition(forBaseModelRaw: parsed.baseModel) else {
            if let canonical = canonicalAgentCatalogEffortSpecifier(specifier),
               validatedAgentCatalogEffortModel(specifier: canonical) != nil
            {
                let catalogDisplayName = AgentModelCatalog.displayName(
                    for: canonical,
                    agentKind: .claudeCode,
                    availability: agentCatalogValidationAvailability
                )
                return "Claude Code \(catalogDisplayName)"
            }
            let trimmed = specifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = ClaudeDiscoveredModelStore.current.models.displayName(forBaseModelRaw: trimmed) ?? trimmed
            return name.isEmpty ? "Claude Code" : "Claude Code \(name)"
        }
        if let effort = parsed.explicitEffortLevel {
            return "Claude Code \(displayName(of: definition)) \(effort.displayName)"
        }
        return "Claude Code \(displayName(of: definition))"
    }

    static func modelsForPicker() -> [AIModel] {
        var models: [AIModel] = [.claudeCode]
        for definition in modelDefinitions + discoveredDefinitions {
            if let legacyModel = legacyModel(forBaseModelRaw: definition.runtimeModelRaw) {
                models.append(legacyModel)
            } else {
                models.append(.claudeCodeModel(specifier: definition.runtimeModelRaw))
            }
            models.append(contentsOf: definition.supportedEfforts.map {
                .claudeCodeModel(specifier: encodedSpecifier(baseModelRaw: definition.runtimeModelRaw, effort: $0))
            })
        }
        return models
    }

    static func compatibleBackendModelsForPicker(_ backendID: ClaudeCodeCompatibleBackendID) -> [AIModel] {
        let config = ClaudeCodeCompatibleBackendStore.shared.config(for: backendID).normalized
        switch config.modelBehavior {
        case .noModel:
            return [.claudeCodeModel(specifier: compatibleBackendSpecifier(backendID: backendID, requestedModelRaw: nil))]
        case .claudeSlotMapping:
            var models: [AIModel] = [
                .claudeCodeModel(specifier: compatibleBackendSpecifier(backendID: backendID, requestedModelRaw: AgentModel.claudeHaiku.rawValue)),
                .claudeCodeModel(specifier: compatibleBackendSpecifier(backendID: backendID, requestedModelRaw: AgentModel.claudeSonnet.rawValue)),
                .claudeCodeModel(specifier: compatibleBackendSpecifier(backendID: backendID, requestedModelRaw: AgentModel.claudeOpus.rawValue))
            ]
            if backendID == .glmZAI {
                models.append(contentsOf: ClaudeCompatibleProviderRuntimeBridge.directSelectableGLMModelRawValues.map {
                    .claudeCodeModel(specifier: compatibleBackendSpecifier(backendID: backendID, requestedModelRaw: $0))
                })
            }
            return models
        }
    }

    static func compatibleBackendDescriptor(for model: AIModel) -> CompatibleBackendModelDescriptor? {
        guard case let .claudeCodeModel(specifier) = model else { return nil }
        return compatibleBackendDescriptor(specifier: specifier)
    }

    static func compatibleBackendID(for model: AIModel) -> ClaudeCodeCompatibleBackendID? {
        compatibleBackendDescriptor(for: model)?.backendID
    }

    static func menu(for models: [AIModel]) -> AIModel.ClaudeCodePickerMenu {
        let sortedModels = AIModel.sortedForPicker(models.filter { $0.providerType == .claudeCode })

        struct Entry {
            let model: AIModel
            let baseModelRaw: String
            let groupDisplayName: String
            let optionDisplayName: String
            let index: Int
            let effort: ClaudeCodeEffortLevel?
        }

        let entries = sortedModels.compactMap { model -> Entry? in
            if compatibleBackendDescriptor(for: model) != nil {
                return nil
            }
            guard model != .claudeCode,
                  let rawSpecifier = model.claudeCodeRuntimeSpecifierRaw
            else {
                return nil
            }
            let specifier = ClaudeModelSpecifier(raw: rawSpecifier)
            guard let definition = definition(forBaseModelRaw: specifier.baseModel) else { return nil }
            return Entry(
                model: model,
                baseModelRaw: definition.runtimeModelRaw,
                groupDisplayName: displayName(of: definition),
                optionDisplayName: specifier.explicitEffortLevel?.displayName ?? "Default",
                index: baseSortRank(definition.runtimeModelRaw),
                effort: specifier.explicitEffortLevel
            )
        }

        let groupedEntries = Dictionary(grouping: entries, by: { $0.baseModelRaw.lowercased() })
        let groups = groupedEntries.compactMap { _, groupEntries -> AIModel.ClaudeCodePickerMenuGroup? in
            guard let representative = groupEntries.min(by: { $0.index < $1.index }) else { return nil }
            var seenRawValues: Set<String> = []
            let hasEffortVariants = groupEntries.contains { $0.effort != nil }
            let visibleEntries = hasEffortVariants
                ? groupEntries.filter { $0.effort != nil }
                : groupEntries
            let options = visibleEntries
                .sorted { lhs, rhs in
                    let leftRank = effortSortRank(lhs.effort)
                    let rightRank = effortSortRank(rhs.effort)
                    if leftRank != rightRank {
                        return leftRank < rightRank
                    }
                    return lhs.model.displayName.localizedCaseInsensitiveCompare(rhs.model.displayName) == .orderedAscending
                }
                .compactMap { entry -> AIModel.ClaudeCodePickerMenuOption? in
                    guard seenRawValues.insert(entry.model.rawValue.lowercased()).inserted else { return nil }
                    let displayName = entry.effort == nil ? entry.groupDisplayName : entry.optionDisplayName
                    return AIModel.ClaudeCodePickerMenuOption(model: entry.model, displayName: displayName)
                }
            guard !options.isEmpty else { return nil }
            return AIModel.ClaudeCodePickerMenuGroup(
                baseModelRaw: representative.baseModelRaw,
                displayName: representative.groupDisplayName,
                options: options,
                rendersAsSubmenu: hasEffortVariants
            )
        }.sorted { lhs, rhs in
            let leftRank = baseSortRank(lhs.baseModelRaw)
            let rightRank = baseSortRank(rhs.baseModelRaw)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        let compatibleGroups = compatibleBackendMenuGroups(for: sortedModels)
        return AIModel.ClaudeCodePickerMenu(defaultOption: nil, groups: groups + compatibleGroups)
    }

    struct SortKey {
        let isCompatibleBackend: Bool
        let baseRank: Int
        let effortRank: Int
        let displayName: String
        let rawValue: String
    }

    /// Precomputes all values used for sorting so that `baseSortRank`'s linear
    /// scan through `modelDefinitions` is paid once per model rather than once
    /// per comparison inside a sort closure.
    static func sortKey(for model: AIModel) -> SortKey {
        SortKey(
            isCompatibleBackend: compatibleBackendDescriptor(for: model) != nil,
            baseRank: baseSortRank(baseModelRaw(for: model)),
            effortRank: effortSortRank(explicitEffort(for: model)),
            displayName: model.displayName,
            rawValue: model.rawValue
        )
    }

    static func precedes(lhsKey: SortKey, lhs: AIModel, rhsKey: SortKey, rhs: AIModel) -> Bool {
        let lhsCompatible = lhsKey.isCompatibleBackend
        let rhsCompatible = rhsKey.isCompatibleBackend
        if lhsCompatible || rhsCompatible {
            if !lhsCompatible { return true }
            if !rhsCompatible { return false }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
        if lhsKey.baseRank != rhsKey.baseRank {
            return lhsKey.baseRank < rhsKey.baseRank
        }
        if lhsKey.effortRank != rhsKey.effortRank {
            return lhsKey.effortRank < rhsKey.effortRank
        }
        let displayComparison = lhsKey.displayName.localizedCaseInsensitiveCompare(rhsKey.displayName)
        if displayComparison != .orderedSame {
            return displayComparison == .orderedAscending
        }
        return lhsKey.rawValue.localizedCaseInsensitiveCompare(rhsKey.rawValue) == .orderedAscending
    }

    static func modelPrecedes(_ lhs: AIModel, _ rhs: AIModel) -> Bool {
        precedes(lhsKey: sortKey(for: lhs), lhs: lhs, rhsKey: sortKey(for: rhs), rhs: rhs)
    }

    private static func definition(forBaseModelRaw raw: String?) -> ModelDefinition? {
        guard let raw else { return nil }
        let normalized = normalizedSpecifier(raw)
        guard !normalized.isEmpty else { return nil }
        let matches: (ModelDefinition) -> Bool = {
            $0.runtimeModelRaw.caseInsensitiveCompare(normalized) == .orderedSame
        }
        return modelDefinitions.first(where: matches) ?? discoveredDefinitions.first(where: matches)
    }

    private static func legacyModel(forBaseModelRaw raw: String) -> AIModel? {
        switch normalizedSpecifier(raw) {
        case "opus": .claudeCodeOpus
        case "sonnet": .claudeCodeSonnet
        case "haiku": .claudeCodeHaiku
        default: nil
        }
    }

    private static func encodedSpecifier(baseModelRaw: String, effort: ClaudeCodeEffortLevel) -> String {
        "\(normalizedSpecifier(baseModelRaw)):\(effort.rawValue)"
    }

    private static func compatibleBackendSpecifier(
        backendID: ClaudeCodeCompatibleBackendID,
        requestedModelRaw: String?
    ) -> String {
        let alias = compatibleBackendAlias(for: backendID)
        guard let requestedModelRaw, !requestedModelRaw.isEmpty else {
            return "\(compatibleBackendSpecifierPrefix)\(alias)"
        }
        return "\(compatibleBackendSpecifierPrefix)\(alias):\(normalizedSpecifier(requestedModelRaw))"
    }

    private static func compatibleBackendDescriptor(specifier rawSpecifier: String) -> CompatibleBackendModelDescriptor? {
        let normalized = normalizedSpecifier(rawSpecifier)
        guard normalized.hasPrefix(compatibleBackendSpecifierPrefix) else { return nil }
        let rest = normalized.dropFirst(compatibleBackendSpecifierPrefix.count)
        let parts = rest.split(separator: ":", maxSplits: 1).map(String.init)
        guard let alias = parts.first,
              let backendID = compatibleBackendID(forAlias: alias) else { return nil }
        let requestedModelRaw = parts.count > 1 ? parts[1] : nil
        let config = ClaudeCodeCompatibleBackendStore.shared.config(for: backendID).normalized

        switch config.modelBehavior {
        case .noModel:
            guard requestedModelRaw == nil || requestedModelRaw == noModelRawValue(for: backendID) else { return nil }
            let name = noModelDisplayName(for: backendID, config: config)
            return CompatibleBackendModelDescriptor(
                backendID: backendID,
                requestedModelRaw: nil,
                groupDisplayName: name,
                optionDisplayName: name,
                modelDisplayName: name
            )
        case let .claudeSlotMapping(mapping):
            let normalizedMapping = mapping.normalized
            let slot = requestedModelRaw ?? AgentModel.claudeSonnet.rawValue
            if backendID == .glmZAI,
               let requestedModelRaw,
               ClaudeCompatibleProviderRuntimeBridge.isDirectSelectableGLMModel(requestedModelRaw)
            {
                let backendDisplayName = displayName(forBackendModelID: requestedModelRaw)
                let groupName = config.normalizedDisplayName
                return CompatibleBackendModelDescriptor(
                    backendID: backendID,
                    requestedModelRaw: requestedModelRaw,
                    groupDisplayName: groupName,
                    optionDisplayName: backendDisplayName,
                    modelDisplayName: "\(groupName) \(backendDisplayName)"
                )
            }
            let optionName: String
            let backendModelID: String
            switch slot {
            case AgentModel.claudeHaiku.rawValue:
                optionName = "Haiku"
                backendModelID = normalizedMapping.haiku
            case AgentModel.claudeSonnet.rawValue:
                optionName = "Sonnet"
                backendModelID = normalizedMapping.sonnet
            case AgentModel.claudeOpus.rawValue:
                optionName = "Opus"
                backendModelID = normalizedMapping.opus
            default:
                return nil
            }
            let backendDisplayName = displayName(forBackendModelID: backendModelID)
            let groupName = config.normalizedDisplayName
            return CompatibleBackendModelDescriptor(
                backendID: backendID,
                requestedModelRaw: slot,
                groupDisplayName: groupName,
                optionDisplayName: "\(backendDisplayName) — \(optionName)",
                modelDisplayName: "\(groupName) \(backendDisplayName) — \(optionName)"
            )
        }
    }

    private static func compatibleBackendMenuGroups(for models: [AIModel]) -> [AIModel.ClaudeCodePickerMenuGroup] {
        let compatibleModels = models.compactMap { model -> (AIModel, CompatibleBackendModelDescriptor)? in
            guard let descriptor = compatibleBackendDescriptor(for: model) else { return nil }
            return (model, descriptor)
        }
        let grouped = Dictionary(grouping: compatibleModels, by: { $0.1.backendID })
        return grouped.compactMap { backendID, entries -> AIModel.ClaudeCodePickerMenuGroup? in
            guard let first = entries.first else { return nil }
            let options = entries
                .sorted { lhs, rhs in
                    let lhsRank = compatibleBackendOptionRank(lhs.1.requestedModelRaw)
                    let rhsRank = compatibleBackendOptionRank(rhs.1.requestedModelRaw)
                    if lhsRank != rhsRank { return lhsRank < rhsRank }
                    return lhs.1.optionDisplayName.localizedCaseInsensitiveCompare(rhs.1.optionDisplayName) == .orderedAscending
                }
                .map { model, descriptor in
                    AIModel.ClaudeCodePickerMenuOption(model: model, displayName: descriptor.optionDisplayName)
                }
            guard !options.isEmpty else { return nil }
            return AIModel.ClaudeCodePickerMenuGroup(
                baseModelRaw: "compatible:\(compatibleBackendAlias(for: backendID))",
                displayName: first.1.groupDisplayName,
                options: options,
                rendersAsSubmenu: options.count > 1
            )
        }.sorted {
            compatibleBackendSortRank($0.baseModelRaw) < compatibleBackendSortRank($1.baseModelRaw)
        }
    }

    private static func compatibleBackendOptionRank(_ rawModel: String?) -> Int {
        switch rawModel {
        case .some(AgentModel.claudeHaiku.rawValue): return 0
        case .some(AgentModel.claudeSonnet.rawValue): return 1
        case .some(AgentModel.claudeOpus.rawValue): return 2
        case let .some(raw):
            if let index = ClaudeCompatibleProviderRuntimeBridge.directSelectableGLMModelRawValues.firstIndex(of: raw) {
                return 10 + index
            }
            return 99
        case nil:
            return 99
        }
    }

    private static func compatibleBackendSortRank(_ raw: String) -> Int {
        if raw.contains(compatibleBackendAlias(for: .glmZAI)) { return 0 }
        if raw.contains(compatibleBackendAlias(for: .kimi)) { return 1 }
        if raw.contains(compatibleBackendAlias(for: .custom)) { return 2 }
        return 99
    }

    private static func compatibleBackendAlias(for id: ClaudeCodeCompatibleBackendID) -> String {
        switch id {
        case .glmZAI: "glmzai"
        case .kimi: "kimi"
        case .custom: "custom"
        }
    }

    private static func compatibleBackendID(forAlias alias: String) -> ClaudeCodeCompatibleBackendID? {
        switch alias.lowercased() {
        case compatibleBackendAlias(for: .glmZAI): .glmZAI
        case compatibleBackendAlias(for: .kimi): .kimi
        case compatibleBackendAlias(for: .custom): .custom
        default: nil
        }
    }

    private static func noModelRawValue(for id: ClaudeCodeCompatibleBackendID) -> String {
        switch id {
        case .glmZAI:
            AgentModel.claudeSonnet.rawValue
        case .kimi:
            AgentModel.kimiCode.rawValue
        case .custom:
            AgentModel.customClaudeCompatible.rawValue
        }
    }

    private static func noModelDisplayName(
        for id: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> String {
        switch id {
        case .kimi:
            "Kimi Code"
        case .glmZAI, .custom:
            config.normalizedDisplayName
        }
    }

    private static func displayName(forBackendModelID modelID: String) -> String {
        if let model = AgentModel(rawValue: modelID) {
            return model.displayName
        }
        return modelID
    }

    private static var agentCatalogValidationAvailability: AgentModelCatalog.AvailabilityContext {
        AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: true,
            codexAvailable: false,
            openCodeAvailable: false,
            cursorAvailable: false,
            zaiConfigured: false
        )
    }

    private static func canonicalAgentCatalogEffortSpecifier(_ rawSpecifier: String) -> String? {
        let normalized = normalizedSpecifier(rawSpecifier)
        let parsed = ClaudeModelSpecifier(raw: normalized)
        guard let baseModel = parsed.baseModel,
              let effort = parsed.explicitEffortLevel
        else {
            return nil
        }
        return encodedSpecifier(baseModelRaw: baseModel, effort: effort)
    }

    private static func baseModelRaw(for model: AIModel) -> String? {
        guard let rawSpecifier = runtimeSpecifierRaw(for: model) else { return nil }
        return ClaudeModelSpecifier(raw: rawSpecifier).baseModel
    }

    private static func explicitEffort(for model: AIModel) -> ClaudeCodeEffortLevel? {
        guard let rawSpecifier = runtimeSpecifierRaw(for: model) else { return nil }
        return ClaudeModelSpecifier(raw: rawSpecifier).explicitEffortLevel
    }

    private static func baseSortRank(_ raw: String?) -> Int {
        guard let raw else { return -1 }
        let normalized = normalizedSpecifier(raw)
        return modelDefinitions.firstIndex {
            $0.runtimeModelRaw.caseInsensitiveCompare(normalized) == .orderedSame
        } ?? Int.max
    }

    private static func effortSortRank(_ effort: ClaudeCodeEffortLevel?) -> Int {
        guard let effort else { return 0 }
        guard let index = pickerEffortOrder.firstIndex(of: effort) else {
            return Int.max
        }
        return index + 1
    }
}
