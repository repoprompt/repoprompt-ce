import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider

enum CodexDynamicModelStore {
    private static let storageKey = "CodexDynamicModelRecords"
    private static let cacheLock = NSLock()
    private static var cachedData: Data?
    private static var cachedRecords: [CodexDynamicModelRecord] = []
    private static var standardDefaultsObserverInstalled = false
    private static var standardCacheValid = false
    private static var standardCachedData: Data?
    private static var standardCachedRecords: [CodexDynamicModelRecord] = []
    private static var standardCachedOptions: (locale: Locale, options: [CodexDynamicModelOption])?
    private static var standardCacheRevisionValue: UInt64 = 0
    static let optionsBudget = 1_048_576
    private static var cachedOptions: (data: Data, locale: Locale, options: [CodexDynamicModelOption])?

    /// Monotonic revision bumped whenever `UserDefaults.standard` dynamic model records change.
    static var standardCacheRevision: UInt64 {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        installStandardDefaultsObserverLocked()
        return standardCacheRevisionValue
    }

    private static func installStandardDefaultsObserverLocked() {
        guard !standardDefaultsObserverInstalled else { return }
        standardDefaultsObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: nil
        ) { _ in
            handleStandardDefaultsDidChange()
        }
    }

    private static func handleStandardDefaultsDidChange() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard standardCacheValid else { return }
        let latestData = UserDefaults.standard.data(forKey: storageKey)
        guard latestData != standardCachedData else { return }
        standardCacheValid = false
        standardCachedOptions = nil
        standardCacheRevisionValue &+= 1
    }

    private static func invalidateStandardCache() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard standardCacheValid else { return }
        standardCacheValid = false
        standardCachedOptions = nil
        standardCacheRevisionValue &+= 1
    }

    static func canonicalRecords(from models: [CodexAppServerClient.RemoteModel]) -> [CodexDynamicModelRecord] {
        models
            .compactMap { canonicalRecord(from: $0) }
            .sorted(by: canonicalRecordSort)
    }

    static func save(_ models: [CodexAppServerClient.RemoteModel], defaults: UserDefaults = .standard) {
        let records = canonicalRecords(from: models)
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: storageKey)
        // A concurrent save can complete between set and locking. Never publish
        // the caller's copy over a newer value in the defaults store.
        if defaults === UserDefaults.standard { invalidateStandardCache() }
    }

    static func load(defaults: UserDefaults = .standard) -> [CodexDynamicModelRecord] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if defaults === UserDefaults.standard { return standardRecordsLocked() }
        return records(for: defaults.data(forKey: storageKey))
    }

    private static func standardRecordsLocked() -> [CodexDynamicModelRecord] {
        installStandardDefaultsObserverLocked()
        guard !standardCacheValid else { return standardCachedRecords }
        let data = UserDefaults.standard.data(forKey: storageKey)
        if data != standardCachedData {
            standardCachedData = data
            standardCachedRecords = data.flatMap { try? JSONDecoder().decode([CodexDynamicModelRecord].self, from: $0) } ?? []
        }
        standardCacheValid = true
        return standardCachedRecords
    }

    /// Called under cacheLock; every caller reads its own defaults payload first.
    private static func records(for data: Data?) -> [CodexDynamicModelRecord] {
        if data != cachedData {
            cachedData = data
            cachedOptions = nil
            cachedRecords = data.flatMap { try? JSONDecoder().decode([CodexDynamicModelRecord].self, from: $0) } ?? []
        }
        return cachedRecords
    }

    static func modelOptions(defaults: UserDefaults = .standard) -> [CodexDynamicModelOption] {
        pickerSnapshot(defaults: defaults).options
    }

    static func pickerSnapshot(
        defaults: UserDefaults = .standard, includeOptions: Bool = true, afterCapture: () -> Void = {}
    ) -> (data: Data?, records: [CodexDynamicModelRecord], options: [CodexDynamicModelOption]) {
        let locale = Locale.current
        let isStandard = defaults === UserDefaults.standard
        cacheLock.lock()
        let data: Data?
        let input: [CodexDynamicModelRecord]
        if isStandard {
            input = standardRecordsLocked()
            data = standardCachedData
            if includeOptions, let cached = standardCachedOptions, cached.locale == locale {
                cacheLock.unlock()
                return (data, input, cached.options)
            }
        } else {
            data = defaults.data(forKey: storageKey)
            input = records(for: data)
            if includeOptions, let data, let cachedOptions, cachedOptions.data == data, cachedOptions.locale == locale {
                cacheLock.unlock()
                return (data, input, cachedOptions.options)
            }
        }
        guard includeOptions else {
            cacheLock.unlock()
            return (data, input, [])
        }
        cacheLock.unlock()
        afterCapture()
        let result = CodexDynamicModelMapper.options(from: input)
        guard let data, !input.isEmpty, data.count <= optionsBudget else { return (data, input, result) }
        // Include a conservative per-option allowance plus all variable-length UTF-8 fields.
        let estimatedBytes = result.reduce(data.count) { size, option in
            size + 512 + ([option.id, option.displayName, option.description, option.baseID] + option.supportedReasoningEffortRawValues + [option.defaultReasoningEffortRawValue].compactMap(\.self)).reduce(0) { $0 + $1.utf8.count }
        }
        guard estimatedBytes <= optionsBudget else { return (data, input, result) }
        cacheLock.lock()
        if isStandard {
            if standardCacheValid, standardCachedData == data, Locale.current == locale {
                standardCachedOptions = (locale, result)
            }
        } else if defaults.data(forKey: storageKey) == data, Locale.current == locale {
            cachedOptions = (data, locale, result)
        }
        cacheLock.unlock()
        return (data, input, result)
    }

    #if DEBUG
        static func test_modelOptions(defaults: UserDefaults, afterCapture: () -> Void) -> [CodexDynamicModelOption] {
            pickerSnapshot(defaults: defaults, afterCapture: afterCapture).options
        }
    #endif

    static func displayName(forModelID id: String, defaults: UserDefaults = .standard) -> String? {
        CodexDynamicModelMapper.displayName(forModelID: id, records: load(defaults: defaults))
    }

    private static func canonicalRecord(from model: CodexAppServerClient.RemoteModel) -> CodexDynamicModelRecord? {
        let id = model.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }

        let canonicalModel = model.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = model.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = model.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultReasoningEffort = model.defaultReasoningEffort.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        var reasoningDescriptionsByEffort: [String: String] = [:]
        for entry in model.supportedReasoningEfforts {
            let effort = entry.reasoningEffort
            guard !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let effortDescription = entry.description.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = reasoningDescriptionsByEffort[effort] {
                if effortDescription.localizedCaseInsensitiveCompare(existing) == .orderedAscending {
                    reasoningDescriptionsByEffort[effort] = effortDescription
                }
            } else {
                reasoningDescriptionsByEffort[effort] = effortDescription
            }
        }
        if let defaultReasoningEffort, reasoningDescriptionsByEffort[defaultReasoningEffort] == nil {
            reasoningDescriptionsByEffort[defaultReasoningEffort] = description
        }
        let knownOrder = Dictionary(uniqueKeysWithValues: CodexReasoningEffort.displayOrder.enumerated().map {
            ($0.element.rawValue, $0.offset)
        })
        let reasoningEfforts = reasoningDescriptionsByEffort.keys.sorted { left, right in
            let leftOrder = knownOrder[left] ?? Int.max
            let rightOrder = knownOrder[right] ?? Int.max
            return leftOrder == rightOrder ? left < right : leftOrder < rightOrder
        }.map { effort in
            CodexDynamicReasoningRecord(
                reasoningEffort: effort,
                description: reasoningDescriptionsByEffort[effort]!
            )
        }

        return CodexDynamicModelRecord(
            id: id,
            model: canonicalModel.isEmpty ? id : canonicalModel,
            displayName: displayName,
            description: description,
            isDefault: model.isDefault,
            supportedReasoningEfforts: reasoningEfforts,
            defaultReasoningEffort: defaultReasoningEffort,
            serviceTiers: model.serviceTiers.sorted {
                if $0.id != $1.id { return $0.id < $1.id }
                if $0.name != $1.name { return $0.name < $1.name }
                return $0.description < $1.description
            }
        )
    }

    private static func canonicalRecordSort(_ lhs: CodexDynamicModelRecord, _ rhs: CodexDynamicModelRecord) -> Bool {
        let lhsID = lhs.id.lowercased()
        let rhsID = rhs.id.lowercased()
        if lhsID != rhsID {
            return lhsID < rhsID
        }
        let lhsModel = lhs.model.lowercased()
        let rhsModel = rhs.model.lowercased()
        if lhsModel != rhsModel {
            return lhsModel < rhsModel
        }
        let displayNameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if displayNameOrder != .orderedSame {
            return displayNameOrder == .orderedAscending
        }
        let descriptionOrder = lhs.description.localizedCaseInsensitiveCompare(rhs.description)
        if descriptionOrder != .orderedSame {
            return descriptionOrder == .orderedAscending
        }
        if lhs.isDefault != rhs.isDefault {
            return lhs.isDefault && !rhs.isDefault
        }
        return (lhs.defaultReasoningEffort ?? "").lowercased() < (rhs.defaultReasoningEffort ?? "").lowercased()
    }
}

enum CodexAIModelCatalog {
    static func modelsForPicker(staticModels: [AIModel]) -> [AIModel] {
        let snapshot = CodexDynamicModelStore.pickerSnapshot()
        return modelsForPicker(staticModels: staticModels, options: snapshot.options, records: snapshot.records)
    }

    static func modelsForPicker(
        staticModels: [AIModel], options: [CodexDynamicModelOption], records: [CodexDynamicModelRecord]
    ) -> [AIModel] {
        let dynamicModels = options.map { AIModel.codexCustom(name: $0.id) }
        if !dynamicModels.isEmpty {
            let dynamicWithFastVariants = dynamicModels + synthesizedFastAIModels(from: dynamicModels, records: records)
            return backfilledRecommendedModels(primary: dynamicWithFastVariants, fallback: staticModels, records: records)
        }
        return staticModels
    }

    private static func backfilledRecommendedModels(
        primary: [AIModel], fallback: [AIModel], records: [CodexDynamicModelRecord]
    ) -> [AIModel] {
        var seen = Set(primary.compactMap { codexOptionIdentity(for: $0, records: records) })
        guard shouldBackfillRecommendedModels(seen) else { return primary }

        var merged = primary
        for model in fallback {
            guard let identity = codexOptionIdentity(for: model, records: records) else { continue }
            if seen.insert(identity).inserted {
                merged.append(model)
            }
        }
        return merged
    }

    private static func shouldBackfillRecommendedModels(_ identities: Set<String>) -> Bool {
        // GPT-6.1 Sol is the recommended default (Codex CLI 0.159.0+). Older live catalogs are
        // backfilled with the static recommended entries so role defaults stay selectable.
        let requiredIdentityGroups: [[String]] = [
            ["gpt-6.1-sol-low"],
            ["gpt-6.1-sol-medium"],
            ["gpt-6.1-sol-high"],
            ["gpt-6-luna-low"],
            ["gpt-5.3-codex", "gpt-5.3-codex-medium"]
        ]
        return requiredIdentityGroups.contains { group in
            !group.contains { identities.contains($0) }
        }
    }

    private static func codexOptionIdentity(for model: AIModel, records: [CodexDynamicModelRecord]) -> String? {
        switch model {
        case let .codexCustom(name):
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized.isEmpty ? nil : canonicalCodexOptionIdentity(normalized, records: records)
        default:
            let rawValue = model.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "codex_cli_"
            guard rawValue.lowercased().hasPrefix(prefix) else { return nil }
            let identity = String(rawValue.dropFirst(prefix.count)).lowercased()
            return identity.isEmpty ? nil : canonicalCodexOptionIdentity(identity, records: records)
        }
    }

    private static func canonicalCodexOptionIdentity(_ raw: String, records: [CodexDynamicModelRecord]) -> String {
        let specifier = CodexModelSpecifier(raw: raw, discoveredRecords: records)
        guard let base = specifier.baseModel?.lowercased(), base == "gpt-5.6" else {
            return raw
        }
        guard let effort = specifier.reasoningEffort else { return "gpt-5.6-sol" }
        return "gpt-5.6-sol-\(effort.rawValue)"
    }

    private static func synthesizedFastAIModels(from models: [AIModel], records: [CodexDynamicModelRecord]) -> [AIModel] {
        var synthesized: [AIModel] = []
        var seen = Set(models.map { $0.modelName.lowercased() })

        for model in models {
            guard case let .codexCustom(name) = model else { continue }
            let specifier = CodexModelSpecifier(raw: name, discoveredRecords: records)
            guard specifier.serviceTier == nil,
                  let baseModel = specifier.baseModel,
                  let fastID = CodexServiceTierVariantCatalog.fastVariantID(
                      baseModelID: baseModel,
                      reasoningEffort: specifier.reasoningEffort,
                      discoveredRecords: records
                  ) else { continue }
            guard seen.insert(fastID.lowercased()).inserted else { continue }
            synthesized.append(.codexCustom(name: fastID))
        }

        return synthesized
    }
}
