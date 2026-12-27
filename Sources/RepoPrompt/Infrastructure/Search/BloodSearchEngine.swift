import Foundation
import os
import RepoPromptProcess
import RepoPromptWorkspaceContext

/// Owner of the optional external `rpce-blood` search engine.
/// With no executable configured, searches run exactly as they do without it.
actor BloodSearchEngine {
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

    /// Version reported by a compatible engine at `path`.
    static func verify(path: String) async throws -> String {
        let client = try await AppSearchEngineClient.launch(executablePath: path)
        let version = await client.version
        await client.shutdown()
        return version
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
        let launch = Task { try await AppSearchEngineClient.launch(executablePath: path) }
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
