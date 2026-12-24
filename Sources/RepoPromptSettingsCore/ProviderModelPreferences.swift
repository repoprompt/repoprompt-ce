import Foundation
import Observation

/// The provider pickers share two existing defaults keys across windows.
/// Read through to defaults so a reset never compares against a window's stale copy.
/// The owning settings model confines the shared instance to its own actor.
@Observable
package final class ProviderModelPreferences {
    private let defaults: UserDefaults

    package init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    package var ollamaModel: String {
        get {
            access(keyPath: \.ollamaModel)
            return defaults.string(forKey: "ollamaModel") ?? ""
        }
        set {
            guard newValue != ollamaModel else { return }
            withMutation(keyPath: \.ollamaModel) {
                defaults.set(newValue, forKey: "ollamaModel")
            }
        }
    }

    package var includeDefaultOpenRouterModels: Bool {
        get {
            access(keyPath: \.includeDefaultOpenRouterModels)
            return defaults.object(forKey: "includeDefaultOpenRouterModels") as? Bool ?? true
        }
        set {
            guard newValue != includeDefaultOpenRouterModels else { return }
            withMutation(keyPath: \.includeDefaultOpenRouterModels) {
                defaults.set(newValue, forKey: "includeDefaultOpenRouterModels")
            }
        }
    }
}
