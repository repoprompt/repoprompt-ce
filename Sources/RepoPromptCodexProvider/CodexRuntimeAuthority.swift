import Foundation

package extension CodexProviderRuntime.Runtime {
    var redactedDiagnosticSummary: String {
        let provenance = switch source {
        case let .bundled(target):
            "bundled:\(target)"
        case .externalOverride:
            "external-override:\(executableURL.lastPathComponent)"
        }
        return "Codex runtime authority: provenance=\(provenance), version=\(version), state=\(CodexRuntimeAuthority.redactedStateDescription(statePaths))"
    }
}

/// The single source of truth for RepoPrompt-managed Codex runtime selection and state.
///
/// Production defaults to the verified bundled package for the running architecture. Advanced
/// users may explicitly select an absolute executable in Settings; ordinary environment and PATH
/// lookup are intentionally not runtime authorities.
package enum CodexRuntimeAuthority {
    package static let bundledVersion = Version(major: 0, minor: 177, patch: 3)
    // Older runtimes do not participate in the rollout writer lock. Both runtime
    // selections use the same managed home, including after a preference change.
    package static let minimumExternalVersion = Version(major: 0, minor: 155, patch: 0)
    package static let externalExecutableOverrideEnvironmentKey = "REPOPROMPT_CODEX_EXECUTABLE"

    /// The persisted preference captured for this application process. Settings writes remain
    /// pending until the next process launch; runtime consumers never reread UserDefaults after
    /// this snapshot has been initialized.
    package struct LaunchSnapshot: Equatable {
        package let selection: CodexRuntimePreferences.Selection

        package init(selection: CodexRuntimePreferences.Selection) {
            self.selection = selection
        }
    }

    package typealias Source = CodexProviderRuntime.Source
    package typealias StatePaths = CodexProviderRuntime.StatePaths
    package typealias Runtime = CodexProviderRuntime.Runtime

    package enum Failure: Error, Equatable, LocalizedError {
        case unsupportedArchitecture(String)
        case bundledResourcesUnavailable
        case bundledPackageMissing(target: String)
        case bundledMetadataUnreadable(target: String)
        case bundledMetadataMismatch(expectedTarget: String, actualTarget: String?, actualVersion: String?)
        case bundledLayoutIncomplete(target: String, missingComponent: String)
        case externalPreferenceMalformed
        case externalOverrideMustBeAbsolute
        case externalOverrideMissing(String)
        case externalOverrideNotExecutable(String)
        case externalOverrideVersionUnreadable(String)
        case externalOverrideTooOld(actual: Version, minimum: Version)

        package var errorDescription: String? {
            switch self {
            case let .unsupportedArchitecture(architecture):
                "RepoPrompt could not start Codex: architecture `\(architecture)` is unsupported. Supported macOS architectures are arm64 and x86_64."
            case .bundledResourcesUnavailable:
                "RepoPrompt could not start Codex: the app's bundled runtime resources are unavailable. Reinstall RepoPrompt CE."
            case let .bundledPackageMissing(target):
                "RepoPrompt could not start Codex: the bundled \(target) package is missing. Reinstall RepoPrompt CE; RepoPrompt will not fall back to PATH."
            case let .bundledMetadataUnreadable(target):
                "RepoPrompt could not start Codex: the bundled \(target) package metadata is missing or corrupt. Reinstall RepoPrompt CE; RepoPrompt will not fall back to PATH."
            case let .bundledMetadataMismatch(expectedTarget, actualTarget, actualVersion):
                "RepoPrompt could not start Codex: bundled package identity mismatch (expected target \(expectedTarget), version \(bundledVersion); found target \(actualTarget ?? "unknown"), version \(actualVersion ?? "unknown")). Reinstall RepoPrompt CE."
            case let .bundledLayoutIncomplete(target, component):
                "RepoPrompt could not start Codex: the bundled \(target) package is incomplete at `\(component)`. Reinstall RepoPrompt CE."
            case .externalPreferenceMalformed:
                "RepoPrompt could not start Codex: the saved custom executable preference has no usable path. Choose another executable in Settings or restore the included runtime."
            case .externalOverrideMustBeAbsolute:
                "RepoPrompt could not start Codex: the local executable configured in Settings must use an absolute path. PATH lookup is not used."
            case let .externalOverrideMissing(path):
                "RepoPrompt could not start Codex: the configured local executable does not exist at `\(path)`. Choose another in Settings or restore the included runtime."
            case let .externalOverrideNotExecutable(path):
                "RepoPrompt could not start Codex: the configured local executable is not executable at `\(path)`. Choose another in Settings or restore the included runtime."
            case let .externalOverrideVersionUnreadable(path):
                "RepoPrompt could not start Codex: the local executable at `\(path)` did not report a compatible Codex version. Version \(minimumExternalVersion) or newer is required by RepoPrompt's external-runtime compatibility contract."
            case let .externalOverrideTooOld(actual, minimum):
                "RepoPrompt could not start Codex: local version \(actual) is too old. Version \(minimum) or newer is required by RepoPrompt's external-runtime compatibility contract; update the configured executable or remove it to use bundled Codex \(bundledVersion)."
            }
        }
    }

    package typealias Version = CodexProviderRuntime.Version

    private struct PackageMetadata: Decodable {
        let layoutVersion: Int
        let version: String
        let target: String
        let variant: String
        let entrypoint: String
        let execServer: String
        let resourcesDir: String
        let pathDir: String
    }

    package typealias VersionReader = (URL, [String: String]) -> Version?

    package static var currentArchitectureTarget: String? {
        #if arch(arm64)
            "aarch64-apple-darwin"
        #elseif arch(x86_64)
            "x86_64-apple-darwin"
        #else
            nil
        #endif
    }

    package static func statePaths(applicationSupportURL: URL? = nil) -> StatePaths {
        let support = applicationSupportURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        #if DEBUG
            let buildChannel = "Debug"
        #else
            let buildChannel = "Release"
        #endif
        let root = support
            .appendingPathComponent("RepoPrompt CE", isDirectory: true)
            .appendingPathComponent("Codex", isDirectory: true)
            .appendingPathComponent(buildChannel, isDirectory: true)
        return StatePaths(
            codexHome: root.appendingPathComponent("home", isDirectory: true),
            sqliteHome: root.appendingPathComponent("sqlite", isDirectory: true)
        )
    }

    package static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        resourcesURL: URL?,
        architectureTarget: String? = currentArchitectureTarget,
        applicationSupportURL: URL? = nil,
        explicitExecutableOverride: String? = nil,
        versionReader: VersionReader
    ) -> Result<Runtime, Failure> {
        let state = statePaths(applicationSupportURL: applicationSupportURL)
        let configuredOverride = explicitExecutableOverride
        if let configuredOverride = configuredOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configuredOverride.isEmpty
        {
            return resolveExternalOverride(
                configuredOverride,
                statePaths: state,
                environment: environment,
                versionReader: versionReader
            )
        }

        guard let architectureTarget else {
            return .failure(.unsupportedArchitecture("unknown"))
        }
        guard architectureTarget == "aarch64-apple-darwin" || architectureTarget == "x86_64-apple-darwin" else {
            return .failure(.unsupportedArchitecture(architectureTarget))
        }
        guard let resourcesURL else {
            return .failure(.bundledResourcesUnavailable)
        }

        let packageRoot = resourcesURL
            .appendingPathComponent("BundledRuntimes", isDirectory: true)
            .appendingPathComponent("Codex", isDirectory: true)
            .appendingPathComponent(architectureTarget, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: packageRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(.bundledPackageMissing(target: architectureTarget))
        }

        let metadataURL = packageRoot.appendingPathComponent("codex-package.json")
        guard let data = try? Data(contentsOf: metadataURL),
              let metadata = try? JSONDecoder().decode(PackageMetadata.self, from: data)
        else {
            return .failure(.bundledMetadataUnreadable(target: architectureTarget))
        }
        guard metadata.layoutVersion == 1,
              metadata.version == bundledVersion.description,
              metadata.target == architectureTarget,
              metadata.variant == "codex",
              metadata.entrypoint == "bin/codex",
              metadata.execServer == "bin/codex-exec-server",
              metadata.resourcesDir == "codex-resources",
              metadata.pathDir == "codex-path"
        else {
            return .failure(
                .bundledMetadataMismatch(
                    expectedTarget: architectureTarget,
                    actualTarget: metadata.target,
                    actualVersion: metadata.version
                )
            )
        }

        let requiredDirectories = [metadata.resourcesDir, metadata.pathDir]
        for relative in requiredDirectories {
            let url = packageRoot.appendingPathComponent(relative, isDirectory: true)
            var componentIsDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &componentIsDirectory), componentIsDirectory.boolValue else {
                return .failure(.bundledLayoutIncomplete(target: architectureTarget, missingComponent: relative))
            }
        }
        let executableURL = packageRoot.appendingPathComponent(metadata.entrypoint)
        let codeModeHostURL = packageRoot.appendingPathComponent("bin/codex-code-mode-host")
        let execServerURL = packageRoot.appendingPathComponent(metadata.execServer)
        for url in [executableURL, codeModeHostURL, execServerURL] where !FileManager.default.isExecutableFile(atPath: url.path) {
            return .failure(
                .bundledLayoutIncomplete(
                    target: architectureTarget,
                    missingComponent: url.path.replacingOccurrences(of: packageRoot.path + "/", with: "")
                )
            )
        }

        return .success(
            Runtime(
                executableURL: executableURL,
                version: bundledVersion,
                source: .bundled(target: architectureTarget),
                statePaths: state
            )
        )
    }

    /// An explicit executable wins. Otherwise resolve the selection supplied by the host,
    /// ignoring the legacy environment override for both inherited and bundled runtimes.
    package static func resolveConfigured(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        resourcesURL: URL?,
        architectureTarget: String? = currentArchitectureTarget,
        applicationSupportURL: URL? = nil,
        explicitExecutableOverride: String? = nil,
        selection: @autoclosure () -> CodexRuntimePreferences.Selection,
        versionReader: VersionReader
    ) -> Result<Runtime, Failure> {
        if let explicitExecutableOverride {
            return resolve(
                environment: environment,
                resourcesURL: resourcesURL,
                architectureTarget: architectureTarget,
                applicationSupportURL: applicationSupportURL,
                explicitExecutableOverride: explicitExecutableOverride,
                versionReader: versionReader
            )
        }

        var configuredEnvironment = environment
        let configuredOverride: String?
        switch selection() {
        case .inherited, .bundled:
            configuredEnvironment.removeValue(forKey: externalExecutableOverrideEnvironmentKey)
            configuredOverride = nil
        case let .external(path):
            configuredEnvironment.removeValue(forKey: externalExecutableOverrideEnvironmentKey)
            configuredOverride = path
        case .invalidExternalPreference:
            return .failure(.externalPreferenceMalformed)
        }

        return resolve(
            environment: configuredEnvironment,
            resourcesURL: resourcesURL,
            architectureTarget: architectureTarget,
            applicationSupportURL: applicationSupportURL,
            explicitExecutableOverride: configuredOverride,
            versionReader: versionReader
        )
    }

    package static func ignoredLegacyEnvironmentOverride(
        environment: [String: String],
        selection: CodexRuntimePreferences.Selection
    ) -> Bool {
        guard selection == .inherited else { return false }
        return !(
            environment[externalExecutableOverrideEnvironmentKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        )
    }

    private static func resolveExternalOverride(
        _ rawPath: String,
        statePaths: StatePaths,
        environment: [String: String],
        versionReader: VersionReader
    ) -> Result<Runtime, Failure> {
        let expandedPath = (rawPath as NSString).expandingTildeInPath
        guard expandedPath.hasPrefix("/") else {
            return .failure(.externalOverrideMustBeAbsolute)
        }
        let url = URL(fileURLWithPath: expandedPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return .failure(.externalOverrideMissing(url.path))
        }
        guard !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: url.path) else {
            return .failure(.externalOverrideNotExecutable(url.path))
        }
        guard let version = versionReader(url, environment) else {
            return .failure(.externalOverrideVersionUnreadable(url.path))
        }
        guard version >= minimumExternalVersion else {
            return .failure(.externalOverrideTooOld(actual: version, minimum: minimumExternalVersion))
        }
        return .success(
            Runtime(
                executableURL: url,
                version: version,
                source: .externalOverride,
                statePaths: statePaths
            )
        )
    }

    fileprivate static func redactedStateDescription(_ paths: StatePaths) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        func redact(_ path: String) -> String {
            path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : "<application-support>/" + URL(fileURLWithPath: path).lastPathComponent
        }
        return "CODEX_HOME=\(redact(paths.codexHome.path)), CODEX_SQLITE_HOME=\(redact(paths.sqliteHome.path))"
    }
}
