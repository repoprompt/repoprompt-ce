import Foundation
import Observation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptShared

/// What native Claude Code's own model list adds to the built-in catalog: concrete models the app
/// does not ship, and the version each "Latest" alias currently resolves to.
struct ClaudeDiscoveredModels: Equatable {
    struct Entry: Equatable {
        let id: String
        let displayName: String
        let description: String?
        let efforts: [ClaudeCodeEffortLevel]
    }

    private(set) var entries: [Entry] = []
    private(set) var aliasVersions: [String: String] = [:]

    init() {}

    init?(modelsJSON: String) {
        guard let list = ClaudeNativeModelList(modelsJSON: modelsJSON) else { return nil }
        self.init(list)
    }

    init(_ list: ClaudeNativeModelList) {
        for (value, id) in list.aliases {
            if let parsed = Self.familyAndVersion(id), parsed.family == ClaudeNativeModelList.strippingLongContext(value) {
                aliasVersions[value] = parsed.version
            }
        }
        entries = list.models.compactMap { model in
            guard Self.isUnknownConcreteID(model.id) else { return nil }
            return Entry(
                id: model.id,
                displayName: Self.derivedName(model.id) ?? model.displayName ?? model.id,
                description: model.description,
                efforts: AgentModelCatalog.claudeMenuEffortOrder.filter(model.efforts.contains)
            )
        }
    }

    func entry(for baseModelRaw: String) -> Entry? {
        entries.first { $0.id.caseInsensitiveCompare(baseModelRaw) == .orderedSame }
    }

    /// Saved selections may outlive discovery. Only constrain a launch when the CLI
    /// has explicitly reported the model's current capabilities.
    func supportedEffort(_ effort: ClaudeCodeEffortLevel?, for id: String?) -> ClaudeCodeEffortLevel? {
        guard let id, let effort, let entry = entry(for: id) else { return effort }
        return entry.efforts.contains(effort) ? effort : nil
    }

    /// "Opus Latest High" becomes "Opus Latest (5.6) High" once the alias has a known version.
    func labeled(_ builtInName: String, alias: String?) -> String {
        guard let version = alias.flatMap({ aliasVersions[$0.lowercased()] }) else { return builtInName }
        return builtInName.replacingOccurrences(of: "Latest", with: "Latest (\(version))")
    }

    /// Names only what discovery adds; nil leaves the built-in name in charge. A saved model keeps a
    /// readable name even when it is no longer listed.
    func displayName(forBaseModelRaw raw: String) -> String? {
        let id = raw.lowercased()
        if let builtIn = AgentModel(rawValue: id) {
            return aliasVersions[id] == nil ? nil : labeled(builtIn.displayName, alias: id)
        }
        guard Self.isUnknownConcreteID(id) else { return nil }
        return entry(for: id)?.displayName ?? Self.derivedName(id) ?? id
    }

    /// A well-formed Claude model ID the app does not ship. Deliberately independent of the stored
    /// list: a saved choice must survive an empty cache, an offline relaunch, or a later list
    /// without it.
    static func isUnknownConcreteID(_ raw: String) -> Bool {
        let id = raw.lowercased()
        return ClaudeNativeModelList.isConcreteID(id) && !builtInIDs.contains(strippingDate(ClaudeNativeModelList.strippingLongContext(id)))
    }

    private static let builtInIDs = Set(AgentModel.modelsForAgent(.claudeCode).map(\.rawValue))

    private static func strippingDate(_ id: String) -> String {
        id.replacingOccurrences(of: #"-[0-9]{8}$"#, with: "", options: .regularExpression)
    }

    private static func familyAndVersion(_ id: String) -> (family: String, version: String)? {
        let parts = strippingDate(ClaudeNativeModelList.strippingLongContext(id)).split(separator: "-").dropFirst()
        let version = parts.dropFirst()
        guard let family = parts.first, family.allSatisfy(\.isLetter), !version.isEmpty,
              version.allSatisfy({ $0.allSatisfy { $0.isNumber || $0 == "." } })
        else { return nil }
        return (String(family), version.joined(separator: "."))
    }

    private static func derivedName(_ id: String) -> String? {
        familyAndVersion(id).map { "\($0.family.capitalized) \($0.version)\(id.hasSuffix("[1m]") ? " (1M)" : "")" }
    }
}

/// Owns the last good model list reported by native Claude Code. Reads never write, and storage is
/// read once per process; only a changed list from a starting session is persisted.
///
/// Observable because a new "Latest" version changes labels but no model identity, so a view that
/// only watches the model list would keep the old name. Catalog reads happen off the main actor
/// too, hence the lock instead of the `@Observable` macro.
final class ClaudeDiscoveredModelStore: Observable, @unchecked Sendable {
    /// Task-local so tests can bind an isolated store without touching the user's defaults.
    static let currentStore = BoxedTaskLocal(ClaudeDiscoveredModelStore(defaults: .standard))
    static var current: ClaudeDiscoveredModelStore {
        currentStore.get()
    }

    private static let storageKey = "ClaudeCodeDiscoveredModelsJSON"

    private let defaults: UserDefaults
    private let observation = ObservationRegistrar()
    private let lock = NSLock()
    @MainActor private var lastReport: ContinuousClock.Instant?
    private var loaded: (json: String?, models: ClaudeDiscoveredModels)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var models: ClaudeDiscoveredModels {
        observation.access(self, keyPath: \.models)
        return lock.withLock { loadedLocked().models }
    }

    @MainActor
    func accept(_ response: NativeAgentRuntimeRuntimeInitStatus.InitializeResponseSnapshot?, for agent: AgentProviderKind) {
        guard agent == .claudeCode, let response,
              let modelsJSON = response.modelsJSON, let reportedAt = response.modelsReportedAt
        else { return }
        accept(modelsJSON: modelsJSON, reportedAt: reportedAt)
    }

    /// Later tool and session updates replay the original initialize snapshot. An older
    /// process must not undo a newer process's discovery, even after an identical refresh.
    @MainActor
    func accept(modelsJSON: String, reportedAt: ContinuousClock.Instant = .now) {
        if let lastReport, reportedAt <= lastReport { return }
        let previous = lock.withLock { loadedLocked() }
        if previous.json == modelsJSON {
            lastReport = reportedAt
            return
        }
        guard let list = ClaudeNativeModelList(modelsJSON: modelsJSON) else { return }
        lastReport = reportedAt
        let next = ClaudeDiscoveredModels(list)
        let changed = next != previous.models
        if changed {
            observation.withMutation(of: self, keyPath: \.models) {
                guard lastReport == reportedAt else { return }
                lock.withLock { loaded = (list.storageJSON, next) }
                AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
            }
        } else {
            lock.withLock { loaded = (list.storageJSON, next) }
        }
        // UserDefaults may synchronously call back into a catalog reader.
        if previous.json != list.storageJSON, lastReport == reportedAt {
            defaults.set(list.storageJSON, forKey: Self.storageKey)
        }
    }

    private func loadedLocked() -> (json: String?, models: ClaudeDiscoveredModels) {
        if let loaded { return loaded }
        let json = defaults.string(forKey: Self.storageKey)
        let models = json.flatMap(ClaudeDiscoveredModels.init(modelsJSON:)) ?? ClaudeDiscoveredModels()
        loaded = (json: json, models: models)
        return (json: json, models: models)
    }
}
