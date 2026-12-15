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
        requiresInstalledCLI: Bool = false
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
            requiresInstalledCLI: requiresInstalledCLI
        )
    }
}

/// A disposable empty workspace shared by prompt-only chat and MCP-only discovery.
final class AntigravityTemporaryWorkspace {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("RepoPromptAntigravity-\(UUID().uuidString)", isDirectory: true)

    func prepare() throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    func makeProvider(includeRepoPromptMCPServer: Bool) -> AntigravityACPAgentProvider {
        AntigravityACPAgentProvider(
            includeRepoPromptMCPServer: includeRepoPromptMCPServer,
            requiresInstalledCLI: true
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

final class AntigravityACPHeadlessAgentProvider: HeadlessAgentProvider {
    private let bridge: ACPHeadlessAgentProviderBridge

    init(modelString: String?) {
        let workspace = AntigravityTemporaryWorkspace()
        bridge = ACPHeadlessAgentProviderBridge(
            providerName: "Google Antigravity",
            makeProvider: {
                try workspace.prepare()
                return workspace.makeProvider(includeRepoPromptMCPServer: true)
            },
            makeRequest: { _, _ in
                ACPRunRequest(
                    agentKind: .antigravity,
                    modelString: modelString,
                    workspacePath: workspace.url.path,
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
