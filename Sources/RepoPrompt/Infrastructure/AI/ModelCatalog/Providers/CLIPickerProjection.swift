import Foundation
import RepoPromptAIContracts

/// One catalog snapshot supplies both membership and sort labels for a rebuild.
struct CLIPickerProjection {
    private let data: Data?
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

    #if DEBUG
        static func testProjection(
            codex: [CodexDynamicModelRecord]? = nil, openCode: [AgentModelOption]?, grokBuild: [AgentModelOption]?
        ) throws -> Self {
            try Self(
                data: codex.map { try JSONEncoder().encode($0) },
                records: codex ?? [],
                codex: codex.map { CodexDynamicModelMapper.options(from: $0) },
                openCode: openCode,
                grokBuild: grokBuild
            )
        }
    #endif

    @MainActor
    final class Order {
        private weak var source: CodexManagedSessionFence?
        private var token: CodexManagedSessionFence.Token?
        private var data: Data?
        private var locale: Locale?
        private var groups: [AIProviderType: (options: [AgentModelOption], models: [AIModel])] = [:]

        /// Even ACP effort parsing consults Codex records. Compare the captured bytes
        /// so canonically equivalent strings cannot mask a change in scalar ordering.
        fileprivate func prepare(data: Data?, fence: CodexManagedSessionFence, locale: Locale) -> Order? {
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
            if let prior = groups[provider], prior.options == options,
               zip(prior.options, options).allSatisfy({ old, new in
                   old.rawValue.utf8.elementsEqual(new.rawValue.utf8) && old.displayName.utf8.elementsEqual(new.displayName.utf8)
               })
            {
                return prior.models
            }
            let models = build()
            #if DEBUG
                materializations += 1
            #endif
            groups[provider] = (options, models)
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
        let labels = Labels(options)
        let models = Set(options.map { model($0.rawValue) })
        return AIModel.sortedForPicker(Array(models), records: records) { labels.label(for: $0.modelName) }
    }

    struct Labels {
        private let options: [AgentModelOption]
        private let index: [String: String]?

        init(_ options: [AgentModelOption]) {
            self.options = options
            // Unicode case-insensitive matching can collapse distinct lowercase keys.
            if options.allSatisfy({ $0.rawValue.utf8.allSatisfy { $0 < 128 } }) {
                index = Dictionary(options.map { ($0.rawValue.lowercased(), $0.displayName) }, uniquingKeysWith: { first, _ in first })
            } else {
                index = nil
            }
        }

        func label(for raw: String) -> String {
            let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return raw }
            if let index, query.utf8.allSatisfy({ $0 < 128 }) { return index[query.lowercased()] ?? raw }
            return options.first { $0.rawValue.caseInsensitiveCompare(query) == .orderedSame }?.displayName ?? raw
        }
    }
}
