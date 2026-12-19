import Foundation
import RepoPromptAIContracts

/// One catalog snapshot supplies both membership and sort labels for a rebuild.
struct CLIPickerProjection {
    let data: Data?
    let records: [CodexDynamicModelRecord]
    let codex: [CodexDynamicModelOption]?
    let openCode: [AgentModelOption]?
    let grokBuild: [AgentModelOption]?

    static func capture(codex: Bool, openCode: Bool, grokBuild: Bool) -> Self {
        let snapshot = CodexDynamicModelStore.pickerSnapshot(includeOptions: codex)
        return Self(
            data: snapshot.data,
            records: snapshot.records,
            codex: codex ? snapshot.options : nil,
            openCode: openCode ? ACPAIModelCatalog.openCodeModelOptionsFromStore() : nil,
            grokBuild: grokBuild ? ACPAIModelCatalog.grokBuildModelOptionsFromStore() : nil
        )
    }

    @MainActor
    final class Order {
        private weak var source: CodexManagedSessionFence?
        private var token: CodexManagedSessionFence.Token?
        private var data: Data?
        private var locale: Locale?
        private struct SortKey {
            let id: String
            let label: String

            func matches(_ option: AgentModelOption) -> Bool {
                id.utf8.elementsEqual(option.rawValue.utf8) && label.utf8.elementsEqual(option.displayName.utf8)
            }
        }

        private var groups: [AIProviderType: (keys: [SortKey], models: [AIModel])] = [:]

        /// Even ACP effort parsing consults Codex records. Compare the captured bytes
        /// so canonically equivalent strings cannot mask a change in scalar ordering.
        fileprivate func prepare(data: Data?, fence: CodexManagedSessionFence, locale: Locale) -> Order? {
            guard (data?.count ?? 0) <= CodexDynamicModelStore.optionsBudget else {
                groups.removeAll()
                self.data = nil
                return nil
            }
            let current = fence.capturePublicationToken()
            if fence.isFenced || fence.isLogoutInProgress || source !== fence || token != current || self.data != data || self.locale != locale {
                groups.removeAll()
                self.data = nil
                guard !fence.isFenced, !fence.isLogoutInProgress else { return nil }
                source = fence
                self.data = data
                self.locale = locale
                token = current
            }
            return self
        }

        #if DEBUG
            private(set) var materializations = 0
        #endif

        fileprivate func resolve(_ provider: AIProviderType, options: [AgentModelOption], build: () -> [AIModel]) -> [AIModel] {
            if let prior = groups[provider], prior.keys.count == options.count,
               zip(prior.keys, options).allSatisfy({ $0.matches($1) })
            {
                return prior.models
            }
            let models = build()
            #if DEBUG
                materializations += 1
            #endif
            // Retain only ordering inputs. A large catalog can still render without being cached.
            var remaining = CodexDynamicModelStore.optionsBudget
            for model in models {
                remaining -= MemoryLayout<AIModel>.stride + model.rawValue.utf8.count
                if remaining < 0 {
                    groups.removeValue(forKey: provider)
                    return models
                }
            }
            for option in options {
                remaining -= MemoryLayout<SortKey>.stride + option.rawValue.utf8.count + option.displayName.utf8.count
                if remaining < 0 {
                    groups.removeValue(forKey: provider)
                    return models
                }
            }
            groups[provider] = (options.map { SortKey(id: $0.rawValue, label: $0.displayName) }, models)
            return models
        }
    }

    @MainActor
    func orderedGroups(
        reusing owner: Order? = nil, fence: CodexManagedSessionFence? = nil, locale: Locale = .current
    ) -> [AIProviderType: [AIModel]] {
        let order = owner?.prepare(data: data, fence: fence ?? .shared, locale: locale)
        var groups: [AIProviderType: [AIModel]] = [:]
        func resolve(_ provider: AIProviderType, _ options: [AgentModelOption], build: () -> [AIModel]) {
            groups[provider] = order?.resolve(provider, options: options, build: build) ?? build()
        }
        if let codex {
            resolve(.codex, []) {
                let models = CodexAIModelCatalog.modelsForPicker(staticModels: AIModel.staticCodexModels, options: codex, records: records)
                return AIModel.sortedForPicker(Array(Set(models)), records: records) { model in
                    if case let .codexCustom(name) = model { return AIModel.codexDisplayName(name, records: records) }
                    return model.displayName
                }
            }
        }
        if let openCode { resolve(.openCode, openCode) { ordered(openCode, model: AIModel.openCodeCustom) } }
        if let grokBuild { resolve(.grokBuild, grokBuild) { ordered(grokBuild, model: AIModel.grokBuildCustom) } }
        return groups
    }

    static func orderedModels(
        _ modelSet: Set<AIModel>, cliGroups: [AIProviderType: [AIModel]]
    ) -> [AIModel] {
        var groupedByProvider = Dictionary(grouping: modelSet, by: \.providerType).mapValues(AIModel.sortedForPicker)
        for (provider, ordered) in cliGroups {
            let available = ordered.filter(\.isAvailable)
            if let existing = groupedByProvider[provider] {
                groupedByProvider[provider] = AIModel.sortedForPicker(Array(Set(existing + available)))
            } else if !available.isEmpty {
                groupedByProvider[provider] = available
            }
        }
        let sortedProviders = groupedByProvider.keys.sorted {
            AIProviderType.displayName(for: $0).localizedCaseInsensitiveCompare(AIProviderType.displayName(for: $1)) == .orderedAscending
        }
        return sortedProviders.flatMap { groupedByProvider[$0] ?? [] }
    }

    private func ordered(_ options: [AgentModelOption], model: (String) -> AIModel) -> [AIModel] {
        let labels = AgentModelOptionLabels(options)
        let models = Set(options.map { model($0.rawValue) })
        return AIModel.sortedForPicker(Array(models), records: records) { labels.label(for: $0.modelName) }
    }
}
