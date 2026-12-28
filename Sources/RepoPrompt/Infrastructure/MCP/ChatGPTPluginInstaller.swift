import Foundation
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptProcess
import RepoPromptShared

/// Activated only by an explicit action in Settings. Use CE's bundled plugin
/// manager with the desktop host's home, never a provider run's managed state.
actor ChatGPTPluginInstaller {
    static let desktop = ChatGPTPluginInstaller()
    private var busy = false

    enum Action { case install, check }

    struct Installation {
        let source: URL
        let copyCreatedAt: Date?

        /// An older desktop process can keep a pre-install MCP session even
        /// when the plugin manager and new threads already see this copy.
        func suggestsRestart(launchedAt: Date?) -> Bool {
            guard let launchedAt, let copyCreatedAt else { return false }
            return launchedAt < copyCreatedAt
        }
    }

    enum Failure: LocalizedError {
        case inProgress
        case managerFailed
        case timeout

        var errorDescription: String? {
            switch self {
            case .inProgress: "Another RepoPrompt window is checking or installing the plugin."
            case .managerFailed: "The local plugin manager failed. Check your ChatGPT plugin settings and marketplace permissions."
            case .timeout: "The plugin manager timed out. Check the installed version in ChatGPT before trying again."
            }
        }
    }

    func perform(_ action: Action) async throws -> Installation {
        guard !busy else { throw Failure.inProgress }
        busy = true
        defer { busy = false }

        let bundle = Bundle.main
        let server = MCPIntegrationHelper.repoPromptMCPConfiguration
        guard let resources = bundle.resourceURL,
              let helper = bundle.url(forAuxiliaryExecutable: "repoprompt-mcp"),
              FileManager.default.isExecutableFile(atPath: server.command),
              URL(fileURLWithPath: server.command).resolvingSymlinksInPath().path == helper.resolvingSymlinksInPath().path
        else { throw ChatGPTPluginPackage.Failure.invalidSource }

        let identity = MCPFilesystemIdentity.current
        let runtime = try CodexRuntimeAuthority.resolve(resourcesURL: resources).get()
        let plugin = try ChatGPTPluginPackage(
            templates: resources.appendingPathComponent("ChatGPT"), server: server, flavor: identity.buildFlavor
        )
        let source = identity.applicationSupportRootURL().appendingPathComponent("ChatGPT/\(plugin.marketplace)")
        return try await Self.run(
            action, plugin: plugin, source: source, home: FileManager.default.homeDirectoryForCurrentUser, executable: runtime.executableURL
        )
    }

    static func run(_ action: Action, plugin: ChatGPTPluginPackage, source: URL, home: URL, executable: URL) async throws -> Installation {
        let codexHome = home.appendingPathComponent(".codex")
        let runner = CLIProcessRunner(config: CLIProcessConfiguration(
            command: executable.path,
            processPurpose: .tool,
            workingDirectory: home.path,
            environmentFilter: { _, _ in
                ["HOME": home.path, "CODEX_HOME": codexHome.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            },
            additionalPaths: [],
            shellLookupMode: .disabled
        ))
        let execute: @Sendable ([String]) async throws -> Data = { args in
            let result = try await runner.run(args: args, stdin: nil, outputMode: .none, timeout: 30, cancelChildOnTaskCancellation: true)
            guard !result.timedOut else { throw Failure.timeout }
            guard result.status == 0 else { throw Failure.managerFailed }
            return result.stdout
        }
        switch action {
        case .install: try await plugin.install(from: source, codexHome: codexHome, execute: execute)
        case .check: try await plugin.checkInstallation(from: source, codexHome: codexHome, execute: execute)
        }
        return try Installation(source: source, copyCreatedAt: plugin.installedCopyCreationDate(in: codexHome))
    }
}
