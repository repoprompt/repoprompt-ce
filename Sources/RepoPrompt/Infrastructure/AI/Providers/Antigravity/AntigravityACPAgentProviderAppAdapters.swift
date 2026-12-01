import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess

extension AntigravityACPAgentProvider {
    init(
        executablePath: String = "agy_acp_server.par",
        harnessPath: String? = nil,
        includeRepoPromptMCPServer: Bool = true,
        isolatedProfile: URL? = nil,
        customAgentName: String? = nil
    ) {
        self.init(
            executablePath: executablePath,
            harnessPath: harnessPath,
            installedRuntime: { AntigravityRuntimeManager.installedRuntimeSync() },
            prepareSessionHome: {
                let sessionHome = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("RepoPrompt CE/Antigravity/Profiles/default", isDirectory: true)
                try FileManager.default.createDirectory(at: sessionHome, withIntermediateDirectories: true)
                return sessionHome
            },
            toolNames: ACPAppToolNameResolution.current,
            installedCLI: { AntigravityCLILocator.installedCommand() },
            includeRepoPromptMCPServer: includeRepoPromptMCPServer,
            isolatedProfile: isolatedProfile,
            customAgentName: customAgentName
        )
    }
}

/// A disposable profile shared by prompt-only chat and MCP-only discovery.
final class AntigravityIsolatedProfile {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("RepoPromptAntigravity-\(UUID().uuidString)", isDirectory: true)
    private let agentName: String
    private let description: String
    private let instructions: String

    var workspace: URL {
        root.appendingPathComponent("workspace", isDirectory: true)
    }

    var url: URL {
        root.appendingPathComponent("profile", isDirectory: true)
    }

    init(agentName: String, description: String, instructions: String = "") {
        self.agentName = agentName
        self.description = description
        self.instructions = instructions
    }

    func prepare() throws {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: workspace, withIntermediateDirectories: true)
        let agents = url.appendingPathComponent("antigravity-cli/agents", isDirectory: true)
        try files.createDirectory(at: agents, withIntermediateDirectories: true)
        try """
        ---
        name: \(agentName)
        description: \(description)
        tools: []
        subagent: false
        commandExecutionPolicy: off
        ---
        \(instructions)
        """.write(to: agents.appendingPathComponent("\(agentName).md"), atomically: true, encoding: .utf8)
    }

    func makeProvider(includeRepoPromptMCPServer: Bool) -> AntigravityACPAgentProvider {
        AntigravityACPAgentProvider(
            includeRepoPromptMCPServer: includeRepoPromptMCPServer,
            isolatedProfile: url,
            customAgentName: agentName
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }
}

final class AntigravityACPHeadlessAgentProvider: HeadlessAgentProvider {
    private let bridge: ACPHeadlessAgentProviderBridge

    init(modelString: String?) {
        let profile = AntigravityIsolatedProfile(agentName: "repoprompt-discovery", description: "Context Builder Agent")
        bridge = ACPHeadlessAgentProviderBridge(
            providerName: "Google Antigravity",
            makeProvider: {
                try profile.prepare()
                return profile.makeProvider(includeRepoPromptMCPServer: true)
            },
            makeRequest: { _, _ in
                ACPRunRequest(
                    agentKind: .antigravity,
                    modelString: modelString,
                    workspacePath: profile.workspace.path,
                    resumeSessionID: nil,
                    attachments: [],
                    taskLabelKind: nil
                )
            },
            makeController: { provider, request, diagnosticSink in
                try ACPAgentSessionController(
                    provider: provider,
                    runRequest: request,
                    host: ACPAgentSessionAppHost(allowsModelCatalogPublication: false),
                    diagnosticSink: diagnosticSink
                )
            },
            beforePrompt: { controller, request in
                guard let model = request.modelString?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !model.isEmpty, model != AgentModel.defaultModel.rawValue else { return }
                try await controller.setSessionModel(model)
            },
            approvalPolicy: .declineUnsupported
        )
    }

    func streamAgentMessage(_ message: AgentMessage, runID: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        try await bridge.streamAgentMessage(message, runID: runID)
    }

    func dispose() async {
        await bridge.dispose()
    }
}

enum AntigravityCLILocator {
    static func installedCommand(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let command = CommandPathResolver.resolve(
            "agy",
            environment: environment,
            additionalPaths: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
            preferredBasenames: ["agy"],
            shellLookupMode: .disabled
        )
        guard CommandPathResolver.launchability(of: command) == .launchable else { return nil }
        return command
    }

    static func isRuntimeInstalled() -> Bool {
        AntigravityRuntimeManager.installedRuntimeSync() != nil || installedCommand() != nil
    }
}
