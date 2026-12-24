import Foundation
import Observation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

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

    /// Decodes each row independently, so one malformed row never costs the rest. Returns nil when
    /// no row names a concrete Claude model; such a list must not replace the last good one.
    ///
    /// Claude Code mostly lists aliases and names the concrete model in `resolvedModel`, so both
    /// fields are discovery sources.
    init?(modelsJSON: String) {
        guard let rows = (try? JSONSerialization.jsonObject(with: Data(modelsJSON.utf8))) as? [Any] else { return nil }
        var seen: Set<String> = []
        for case let row as [String: Any] in rows {
            // Claude Code marks models the account can see but not select.
            guard row["disabled"] as? Bool != true, let value = Self.normalized(row["value"]) else { continue }
            let resolved = Self.normalized(row["resolvedModel"]).map(Self.strippingLongContext)
            guard let id = [value, resolved].compactMap(\.self).first(where: Self.isConcreteID) else { continue }

            if id != value, let parsed = Self.familyAndVersion(id), parsed.family == Self.strippingLongContext(value) {
                aliasVersions[value] = parsed.version
            }
            guard seen.insert(id).inserted, Self.isUnknownConcreteID(id) else { continue }
            let efforts = Set((row["supportedEffortLevels"] as? [Any] ?? []).compactMap { ClaudeCodeEffortLevel.parse($0 as? String) })
            entries.append(Entry(
                id: id,
                displayName: Self.derivedName(id) ?? (id == value ? row["displayName"] as? String : nil) ?? id,
                description: row["description"] as? String,
                efforts: AgentModelCatalog.claudeMenuEffortOrder.filter(efforts.contains)
            ))
        }
        guard !seen.isEmpty else { return nil }
    }

    func entry(for baseModelRaw: String) -> Entry? {
        entries.first { $0.id.caseInsensitiveCompare(baseModelRaw) == .orderedSame }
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
        return isConcreteID(id) && !builtInIDs.contains(strippingDate(strippingLongContext(id)))
    }

    private static let builtInIDs = Set(AgentModel.modelsForAgent(.claudeCode).map(\.rawValue))

    /// Excludes aliases, other vendors' models and cloud-specific spellings. ":" is excluded
    /// because the app uses it to encode effort.
    private static func isConcreteID(_ id: String) -> Bool {
        id.range(of: #"^claude-(?=.*[0-9])[a-z0-9.-]+(\[1m\])?$"#, options: .regularExpression) != nil
    }

    private static func normalized(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.lowercased()
    }

    private static func strippingLongContext(_ id: String) -> String {
        id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id
    }

    private static func strippingDate(_ id: String) -> String {
        id.replacingOccurrences(of: #"-[0-9]{8}$"#, with: "", options: .regularExpression)
    }

    private static func familyAndVersion(_ id: String) -> (family: String, version: String)? {
        let parts = strippingDate(strippingLongContext(id)).split(separator: "-").dropFirst()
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
    @TaskLocal static var current = ClaudeDiscoveredModelStore(defaults: .standard)

    private static let storageKey = "ClaudeCodeDiscoveredModelsJSON"

    private let defaults: UserDefaults
    private let observation = ObservationRegistrar()
    private let lock = NSLock()
    private var loaded: (json: String?, models: ClaudeDiscoveredModels)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var models: ClaudeDiscoveredModels {
        observation.access(self, keyPath: \.models)
        return lock.withLock { loadedLocked().models }
    }

    /// The caller must pass only a list reported by native Claude Code, never by a compatible backend.
    func accept(modelsJSON: String) {
        let didChange = lock.withLock { () -> Bool in
            let previous = loadedLocked()
            guard modelsJSON != previous.json, let models = ClaudeDiscoveredModels(modelsJSON: modelsJSON) else { return false }
            loaded = (json: modelsJSON, models: models)
            defaults.set(modelsJSON, forKey: Self.storageKey)
            return models != previous.models
        }
        guard didChange else { return }
        // After publishing, so a catalog producer that read the old list is refused and an observer
        // that read it is notified.
        AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        observation.withMutation(of: self, keyPath: \.models) {}
    }

    private func loadedLocked() -> (json: String?, models: ClaudeDiscoveredModels) {
        if let loaded { return loaded }
        let json = defaults.string(forKey: Self.storageKey)
        let models = json.flatMap(ClaudeDiscoveredModels.init(modelsJSON:)) ?? ClaudeDiscoveredModels()
        loaded = (json: json, models: models)
        return (json: json, models: models)
    }
}
