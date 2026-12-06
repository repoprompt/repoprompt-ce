import Foundation
import RepoPromptSettingsCore

package enum CodexCapabilityPreference: CaseIterable {
    case apps
    case plugins
    case mcpElicitation
    case toolSuggestions

    package var defaultsKey: String {
        switch self {
        case .apps:
            "enableCodexApps"
        case .plugins:
            "enableCodexPlugins"
        case .mcpElicitation:
            "enableCodexMCPElicitation"
        case .toolSuggestions:
            "enableCodexToolSuggestions"
        }
    }

    package func isEnabled(defaults: UserDefaults) -> Bool {
        Self.isEnabled(persistedValue: defaults.object(forKey: defaultsKey) as? Bool)
    }

    package static func isEnabled(persistedValue: Bool?) -> Bool {
        persistedValue ?? false
    }

    package func setEnabled(_ value: Bool, defaults: UserDefaults) {
        defaults.set(value, forKey: defaultsKey)
    }
}

package enum CodexMemories {
    package static let defaultsKey = "enableCodexMemories"

    @MainActor
    package static var isEnabled: Bool {
        isEnabled(persistedValue: GlobalSettingsStore.shared.scalarPreferences.agentMode?.codexMemoriesEnabled)
    }

    package static func isEnabled(defaults: UserDefaults) -> Bool {
        isEnabled(persistedValue: defaults.object(forKey: defaultsKey) as? Bool)
    }

    package static func isEnabled(persistedValue: Bool?) -> Bool {
        persistedValue ?? false
    }

    package static func setEnabled(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: defaultsKey)
    }
}
