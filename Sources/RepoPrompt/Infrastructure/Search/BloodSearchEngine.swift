import Foundation
import os
import RepoPromptAIContracts
import RepoPromptProcess
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

/// Owner of the optional external `rpce-blood` search engine.
/// With no executable configured, searches run exactly as they do without it.
actor BloodSearchEngine {
    /// Stored instead of a path to mean the `rpce-blood` on the login shell's PATH.
    static let commandName = "rpce-blood"

    /// Mirrors the persisted setting so a search never waits for the main actor.
    private nonisolated let executablePath = OSAllocatedUnfairLock<String?>(initialState: nil)
    private var running: (path: String, launch: Task<AppSearchEngineClient, Error>)?

    nonisolated func configure(executablePath path: String?) {
        executablePath.withLock { $0 = path }
        Task { await retireIfReplaced() }
    }

    nonisolated var candidateFilter: WorkspaceSearchCandidateFilter {
        WorkspaceSearchCandidateFilter { [self] paths, needles in
            guard let path = executablePath.withLock({ $0 }) else { return nil }
            do {
                return try await client(path: path).candidates(paths: paths, needles: needles)
            } catch let error as AppSearchEngineError {
                // Report it rather than quietly searching another way: the user chose this engine.
                throw StoreBackedWorkspaceSearchError.searchEngineUnavailable(reason: error.localizedDescription)
            }
        }
    }

    /// The executable and version of the compatible engine that `setting` selects.
    static func verify(setting: String) async throws -> (path: String, version: String) {
        let path = try await locate(setting)
        let client = try await AppSearchEngineClient.launch(executablePath: path)
        let version = await client.version
        await client.shutdown()
        return (path, version)
    }

    private static func locate(_ setting: String) async throws -> String {
        guard !setting.contains("/") else { return setting }
        let environment = await ProcessEnvironmentBuilder.build(ProcessEnvironmentRequest(purpose: .cliRunner)).environment
        let path = CommandPathResolver.resolve(setting, environment: environment, additionalPaths: [], shellLookupMode: .disabled)
        guard path.contains("/") else {
            throw AppSearchEngineError.launchFailed("\(setting) was not found on your PATH.")
        }
        return path
    }

    private func client(path: String) async throws -> AppSearchEngineClient {
        if let running, running.path == path {
            if case let .success(client) = await running.launch.result, await !client.isClosed {
                return client
            }
            // Only the search that hit the failure reports it; the next one starts a new process.
            if self.running?.launch == running.launch { self.running = nil }
        }
        if let running, running.path == path {
            return try await running.launch.value
        }
        retire()
        let launch = Task { try await AppSearchEngineClient.launch(executablePath: Self.locate(path)) }
        running = (path, launch)
        return try await launch.value
    }

    private func retireIfReplaced() {
        if let running, running.path != executablePath.withLock({ $0 }) { retire() }
    }

    private func retire() {
        guard let launch = running?.launch else { return }
        running = nil
        Task { try? await launch.value.shutdown() }
    }
}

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
