import Foundation
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Copies rpce-blood's `models.json` into the app's global model settings.
@MainActor
enum BloodModelsImport {
    /// Outcome of the last import, for Settings.
    private(set) static var status: String?

    static func run() {
        do {
            let store = GlobalSettingsStore.shared
            let current = store.globalAgentModelsProfile()
            let result = try BloodModelsFile.apply(Data(contentsOf: BloodModelsFile.defaultURL), to: current) {
                AIModel.fromModelName($0) != nil
            }
            if result.profile != current {
                store.setGlobalAgentModelsProfile(result.profile, contextBuilderWriteIntent: .userInitiated)
            }
            status = (["Models loaded from ~/.rpce-blood/models.json."] + result.notes).joined(separator: "\n")
        } catch {
            status = "Models were not loaded from ~/.rpce-blood/models.json: \(error.localizedDescription)"
        }
    }
}
