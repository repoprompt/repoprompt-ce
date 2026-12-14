import Foundation
import RepoPromptCodexProvider
import RepoPromptProcess

extension CodexProviderHelpers {
    /// Returns a fresh app-server client for non-agent Codex flows.
    /// These flows should not share transport/process state across chat, health checks,
    /// and model polling because failures become sticky across otherwise unrelated work.
    static func makeOwnedNonAgentAppServerClient(
        launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot? = nil,
        optOutNotificationMethods: [String] = []
    ) -> CodexAppServerClient {
        CodexAppServerClient(
            launchSnapshot: launchSnapshot ?? CodexRuntimeAuthority.currentLaunchSnapshot(),
            optOutNotificationMethods: optOutNotificationMethods
        )
    }

    static func resolveCodexExecutable(
        commandName: String = CLILaunchProfiles.codex.commandName,
        environment: [String: String],
        additionalPathHints: [String] = CLILaunchProfiles.codex.supplementalSearchPaths,
        launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot? = nil,
        logger: ((String) -> Void)? = nil,
        selection: CodexRuntimePreferences.Selection? = nil
    ) -> CodexExecutableResolution {
        resolveCodexExecutable(
            commandName: commandName,
            environment: environment,
            additionalPathHints: additionalPathHints,
            resourcesURL: Bundle.main.resourceURL,
            logger: logger,
            selection: launchSnapshot?.selection ?? selection ?? CodexRuntimeAuthority.currentLaunchSnapshot().selection,
            versionReader: CodexExternalVersionProbe.cachedExternalVersion
        )
    }

    static func preflightCodexExecutable(
        commandName: String = CLILaunchProfiles.codex.commandName,
        additionalPathHints: [String] = CLILaunchProfiles.codex.supplementalSearchPaths,
        enableDebugLogging: Bool = false,
        logCollector: CLIProcessLogCollector? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        shellEnvironmentProvider: ProcessEnvironmentBuilder.ShellEnvironmentProvider? = nil,
        launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot? = nil
    ) async -> CodexExecutableResolution {
        await preflightCodexExecutable(
            commandName: commandName,
            additionalPathHints: additionalPathHints,
            enableDebugLogging: enableDebugLogging,
            logCollector: logCollector,
            inheritedEnvironment: inheritedEnvironment,
            shellEnvironmentProvider: shellEnvironmentProvider,
            resourcesURL: Bundle.main.resourceURL,
            environmentFilter: { await ProviderEnvironmentFiltering.filter($0, for: .codexExec) },
            selection: { (launchSnapshot ?? CodexRuntimeAuthority.currentLaunchSnapshot()).selection },
            versionReader: { CodexExternalVersionProbe.cachedExternalVersion(executableURL: $0, environment: $1) }
        )
    }

    static func preflightCodexRuntimeSettings(
        enableDebugLogging: Bool = false,
        logCollector: CLIProcessLogCollector? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        shellEnvironmentProvider: ProcessEnvironmentBuilder.ShellEnvironmentProvider? = nil,
        activeSelection injectedActiveSelection: CodexRuntimePreferences.Selection? = nil,
        pendingSelection injectedPendingSelection: CodexRuntimePreferences.Selection? = nil
    ) async -> CodexRuntimeSettingsPreflight {
        await preflightCodexRuntimeSettings(
            enableDebugLogging: enableDebugLogging,
            logCollector: logCollector,
            inheritedEnvironment: inheritedEnvironment,
            shellEnvironmentProvider: shellEnvironmentProvider,
            resourcesURL: Bundle.main.resourceURL,
            environmentFilter: { await ProviderEnvironmentFiltering.filter($0, for: .codexExec) },
            activeSelection: injectedActiveSelection ?? CodexRuntimePreferences.activeSelection,
            pendingSelection: { injectedPendingSelection ?? CodexRuntimePreferences.selection() },
            versionReader: { CodexExternalVersionProbe.cachedExternalVersion(executableURL: $0, environment: $1) }
        )
    }
}
