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

extension CodexRuntimePreferences {
    /// Returns the process-active choice from the single runtime authority. Pending choices only
    /// become active in the next process, including when Settings opens before any client.
    static var activeSelection: Selection {
        CodexRuntimeAuthority.currentLaunchSnapshot().selection
    }

    static func selection() -> Selection {
        selection(defaults: .standard)
    }

    static func setSelection(_ value: Selection) {
        setSelection(value, defaults: .standard)
    }
}

extension CodexRuntimeAuthority {
    private static let launchSnapshotLock = NSLock()
    private static var storedLaunchSnapshot: LaunchSnapshot?

    /// Builds a deterministic launch snapshot without touching process-global state. Tests inject
    /// these values into runtime consumers instead of resetting the process snapshot.
    static func makeLaunchSnapshot(defaults: UserDefaults = .standard) -> LaunchSnapshot {
        LaunchSnapshot(selection: CodexRuntimePreferences.selection(defaults: defaults))
    }

    /// Captures the persisted runtime choice once, before the app creates settings or provider
    /// clients. Repeated calls are intentionally no-ops so a settings write cannot retarget this
    /// process; the next app launch captures the new persisted value.
    @discardableResult
    static func initializeLaunchSnapshot(defaults: UserDefaults = .standard) -> LaunchSnapshot {
        let candidate = makeLaunchSnapshot(defaults: defaults)
        launchSnapshotLock.lock()
        if let storedLaunchSnapshot {
            launchSnapshotLock.unlock()
            return storedLaunchSnapshot
        }
        storedLaunchSnapshot = candidate
        launchSnapshotLock.unlock()
        return candidate
    }

    /// Returns the immutable process launch choice. Production initializes this explicitly from
    /// `RepoPromptApplication.main`; the fallback keeps non-app callers safe without exposing a
    /// reset API.
    static func currentLaunchSnapshot() -> LaunchSnapshot {
        launchSnapshotLock.lock()
        if let storedLaunchSnapshot {
            launchSnapshotLock.unlock()
            return storedLaunchSnapshot
        }
        let snapshot = makeLaunchSnapshot()
        storedLaunchSnapshot = snapshot
        launchSnapshotLock.unlock()
        return snapshot
    }

    private static func reader(_ injected: ((URL) -> String?)?) -> VersionReader {
        guard let injected else { return CodexExternalVersionProbe.cachedExternalVersion }
        return { url, _ in injected(url).flatMap(Version.parse) }
    }

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        resourcesURL: URL? = Bundle.main.resourceURL,
        architectureTarget: String? = currentArchitectureTarget,
        applicationSupportURL: URL? = nil,
        explicitExecutableOverride: String? = nil,
        externalVersionReader: ((URL) -> String?)? = nil
    ) -> Result<Runtime, Failure> {
        resolve(
            environment: environment,
            resourcesURL: resourcesURL,
            architectureTarget: architectureTarget,
            applicationSupportURL: applicationSupportURL,
            explicitExecutableOverride: explicitExecutableOverride,
            versionReader: reader(externalVersionReader)
        )
    }

    static func resolveConfigured(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        resourcesURL: URL? = Bundle.main.resourceURL,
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
            resourcesURL: resourcesURL,
            architectureTarget: architectureTarget,
            applicationSupportURL: applicationSupportURL,
            explicitExecutableOverride: explicitExecutableOverride,
            selection: launchSnapshot?.selection
                ?? selection
                ?? defaults.map { CodexRuntimePreferences.selection(defaults: $0) }
                ?? currentLaunchSnapshot().selection,
            versionReader: reader(externalVersionReader)
        )
    }
}
