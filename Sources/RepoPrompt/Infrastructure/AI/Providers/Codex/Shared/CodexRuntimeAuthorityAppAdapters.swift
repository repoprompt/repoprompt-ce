import Foundation
import RepoPromptCodexProvider

extension CodexProviderRuntime.Runtime {
    func prepareState(
        fileManager: FileManager = .default,
        ordinaryCodexHomeURL: URL? = nil
    ) throws {
        try fileManager.createDirectory(at: statePaths.codexHome, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: statePaths.sqliteHome, withIntermediateDirectories: true)
        let ordinaryCodexHome = ordinaryCodexHomeURL
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        try CodexGlobalInstructionsProjection.prepare(
            ordinaryCodexHome: ordinaryCodexHome,
            managedCodexHome: statePaths.codexHome,
            fileManager: fileManager
        )
    }
}

extension CodexRuntimeAuthority {
    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        architectureTarget: String? = currentArchitectureTarget,
        applicationSupportURL: URL? = nil,
        explicitExecutableOverride: String? = nil,
        externalVersionReader: ((URL) -> String?)? = nil
    ) -> Result<Runtime, Failure> {
        resolve(
            environment: environment,
            resourcesURL: Bundle.main.resourceURL,
            architectureTarget: architectureTarget,
            applicationSupportURL: applicationSupportURL,
            explicitExecutableOverride: explicitExecutableOverride,
            externalVersionReader: externalVersionReader
        )
    }

    static func resolveConfigured(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        architectureTarget: String? = currentArchitectureTarget,
        applicationSupportURL: URL? = nil,
        explicitExecutableOverride: String? = nil,
        defaults: UserDefaults? = nil,
        launchSnapshot: LaunchSnapshot? = nil,
        selection: CodexRuntimePreferences.Selection? = nil,
        externalVersionReader: ((URL) -> String?)? = nil
    ) -> Result<Runtime, Failure> {
        resolveConfigured(
            environment: environment,
            resourcesURL: Bundle.main.resourceURL,
            architectureTarget: architectureTarget,
            applicationSupportURL: applicationSupportURL,
            explicitExecutableOverride: explicitExecutableOverride,
            defaults: defaults,
            launchSnapshot: launchSnapshot,
            selection: selection,
            externalVersionReader: externalVersionReader
        )
    }
}
