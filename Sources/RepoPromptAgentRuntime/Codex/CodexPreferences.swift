import Foundation
import os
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

package enum CodexDebugLogging {
    package static let defaultsKey = "enableCodexDebugLogging"

    /// A closure stored directly in the generic lock is reabstracted on each inout
    /// writeback, even when only reading it. Snapshot a concrete value instead.
    private struct Provider {
        let read: @Sendable () -> Bool
    }

    private static let providerLock = OSAllocatedUnfairLock(initialState: Provider(read: { false }))

    package static var isEnabled: Bool {
        let provider = providerLock.withLock { $0 }
        return provider.read()
    }

    @discardableResult
    package static func installProvider(_ provider: @escaping @Sendable () -> Bool) -> @Sendable () -> Bool {
        let previous = providerLock.withLock { current in
            defer { current = Provider(read: provider) }
            return current
        }
        // Release captures outside the lock in case their teardown reads this preference.
        return previous.read
    }
}
