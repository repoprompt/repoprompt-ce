import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess

/// Google Antigravity's official ACP runtime provider.
/// Uses the installed CLI or the managed runtime retained for existing profiles.
package struct AntigravityACPAgentProvider: ACPAgentProvider {
    /// agy ACP 1.5.17 truncates model-facing prompt text after this many UTF-8 bytes.
    package static let maximumPromptTextBytes = AgentToolDiffLimits.antigravityMaximumPromptTextBytes

    static let yoloLaunchArgument = "--dangerously-skip-permissions"

    /// An interactive session may omit MCP. Tool and permission policy follows
    /// the operation, independently of the server list or the selected runtime.
    package enum Operation {
        case agentMode, contextBuilder, chat, modelDiscovery
    }

    package let providerID: ACPProviderID = .antigravity
    package let executablePath: String
    package let harnessPath: String?
    private let installedRuntime: @Sendable () -> (command: String, harness: String)?
    private let prepareSessionHome: @Sendable () throws -> URL
    private let installedCLI: @Sendable () -> String?
    private let includeRepoPromptMCPServer: Bool
    let operation: Operation
    private var requiresInstalledCLI: Bool {
        operation == .chat || operation == .contextBuilder
    }

    private let toolNames: ACPToolNameResolution

    package init(
        executablePath: String,
        harnessPath: String?,
        installedRuntime: @escaping @Sendable () -> (command: String, harness: String)?,
        prepareSessionHome: @escaping @Sendable () throws -> URL,
        toolNames: ACPToolNameResolution,
        installedCLI: @escaping @Sendable () -> String? = { nil },
        includeRepoPromptMCPServer: Bool = true,
        operation: Operation = .agentMode
    ) {
        self.executablePath = executablePath
        self.harnessPath = harnessPath
        self.installedRuntime = installedRuntime
        self.prepareSessionHome = prepareSessionHome
        self.toolNames = toolNames
        self.installedCLI = installedCLI
        self.operation = operation
        self.includeRepoPromptMCPServer = includeRepoPromptMCPServer && (operation == .agentMode || operation == .contextBuilder)
    }

    var headlessToolPolicy: AntigravityHeadlessToolPolicy? {
        guard operation != .agentMode else { return nil }
        return AntigravityHeadlessToolPolicy(allowsRepoPrompt: includeRepoPromptMCPServer, toolNames: toolNames)
    }

    package func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        if installedCLI() != nil { return .supported }
        guard !requiresInstalledCLI else {
            throw AIProviderError.invalidConfiguration(detail: "Install the Antigravity CLI and sign in with agy to run this task.")
        }
        let managed = installedRuntime()
        let candidates = [managed?.command, executablePath].compactMap(\.self) + ["/usr/local/bin/agy_acp_server.par", NSHomeDirectory() + "/.local/bin/agy_acp_server.par"]
        guard candidates.contains(where: { FileManager.default.isExecutableFile(atPath: $0) || FileManager.default.fileExists(atPath: $0) }) else {
            throw AIProviderError.invalidConfiguration(detail: "Google Antigravity ACP runtime not found. Install Antigravity ACP and make agy_acp_server.par available on PATH.")
        }
        return .supported
    }

    package func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        guard operation == .agentMode || !request.autoApproveAllToolPermissions else {
            throw AIProviderError.invalidConfiguration(detail: "Full Access is only available in interactive Antigravity sessions.")
        }
        let managed = installedRuntime()
        // Existing managed profiles retain their original runtime and session storage.
        // Context Builder and Chat require the installed CLI. Model polling follows Agent Mode.
        if managed == nil || requiresInstalledCLI, let cli = installedCLI() {
            let identity = try ExecutableFileIdentity.captureForTrustedPathLaunch(atPath: cli)
            var arguments = ["acp"]
            if request.autoApproveAllToolPermissions {
                arguments.append(Self.yoloLaunchArgument)
            }
            return ACPLaunchConfiguration(
                providerID: providerID,
                command: cli,
                arguments: arguments,
                environment: [:],
                workingDirectory: request.workspacePath,
                additionalPathHints: [],
                enableDebugLogging: false,
                expectedExecutableIdentity: identity
            )
        }
        guard !requiresInstalledCLI else {
            throw AIProviderError.invalidConfiguration(detail: "The installed Antigravity CLI is unavailable.")
        }
        let command = managed?.command ?? executablePath
        let resolvedHarness = harnessPath ?? managed?.harness
        let sessionHome = try prepareSessionHome()
        var environment = ["AGY_ACP_FORCE_FILE_STORAGE": "1", "GEMINI_HOME": sessionHome.path]
        if let resolvedHarness, !resolvedHarness.isEmpty { environment["ANTIGRAVITY_HARNESS_PATH"] = resolvedHarness }
        return ACPLaunchConfiguration(
            providerID: providerID,
            command: command,
            arguments: [],
            environment: environment,
            workingDirectory: request.workspacePath,
            additionalPathHints: ["~/.local/bin", "/usr/local/bin"],
            enableDebugLogging: false,
            explicitEnvironmentKeys: Set(environment.keys)
        )
    }

    package func makeSessionConfiguration(for request: ACPRunRequest, mcpServer: RepoPromptMCPServerConfiguration) throws -> ACPSessionConfiguration {
        let mode: ACPSessionConfiguration.Mode = if let id = request.resumeSessionID, !id.isEmpty { .load(existingSessionID: id) } else { .new }
        // Keep the app-backed MCP contract. The controller injects the current
        // launch carrier before Antigravity starts its MCP child.
        return try ACPSessionConfiguration(mode: mode, workingDirectory: request.workspacePath ?? FileManager.default.temporaryDirectory.path, mcpServers: includeRepoPromptMCPServer ? [mcpServer] : [])
    }

    package func buildPromptBlocks(for message: AgentMessage, request: ACPRunRequest) throws -> [[String: Any]] {
        let systemPrompt = message.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = request.resumeSessionID == nil && !systemPrompt.isEmpty
            ? systemPrompt + "\n\n" + message.userMessage
            : message.userMessage
        return try ACPPromptContentBuilder.blocks(
            text: text,
            attachments: request.attachments,
            oracleAttachments: message.attachments
        )
    }

    package func normalizeSessionUpdate(_ payload: [String: Any], sessionID: String) -> [NormalizedAgentRuntimeEvent] {
        ACPDefaultSessionUpdateNormalizer.normalize(payload, providerID: providerID, toolNames: toolNames)
    }

    package func preferredAuthMethodID(context: ACPAuthenticationContext) -> String? {
        if requiresInstalledCLI || (installedCLI() != nil && installedRuntime() == nil) {
            return nil
        }
        return "oauth-personal"
    }

    package func shouldEmitStderrLine(_: String) -> Bool {
        // Antigravity process stderr is diagnostic-only, never transcript content.
        // The controller retains non-discarded stderr for diagnostics and surfaces
        // the latest line when the process times out or exits unexpectedly.
        false
    }

    package func stderrLineDisposition(_ line: String) -> ACPStderrLineDisposition {
        // Antigravity writes its Python harness and raw websocket frames to stderr
        // (for example `I0906 ... local_connection.py ... RAW WS MSG`).
        // Discard raw websocket frames before they reach diagnostic buffers or
        // error previews, because frame payloads can contain arbitrary assistant
        // text, tool errors, or full prompt bodies. Keep all other stderr in
        // diagnostics only so process logs never render as chat transcript rows.
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let frameHeader = #"^[DIWEF]\d{4}\s+(?:\d{2}:\d{2}:\d{2}(?:\.\d+)?\s+)?\d+\s+local_connection\.py(?::\d+\])?\s+RAW WS MSG\b"#
        if trimmed.range(of: frameHeader, options: .regularExpression) != nil {
            return .discard
        }
        return .diagnosticsOnly
    }

    package func normalizeError(_ error: Error) -> Error {
        error
    }
}

/// Checks what the CLI reports. Tool metadata cannot authorize a permission request
/// or prevent a native action that the user's CLI settings already allowed.
struct AntigravityHeadlessToolPolicy {
    let allowsRepoPrompt: Bool
    let toolNames: ACPToolNameResolution
    private var openCalls: [Data: String] = [:]
    private(set) var violation: String?

    init(allowsRepoPrompt: Bool, toolNames: ACPToolNameResolution) {
        self.allowsRepoPrompt = allowsRepoPrompt
        self.toolNames = toolNames
    }

    mutating func check(_ update: [String: Any], forCurrentSession: Bool) -> String? {
        guard forCurrentSession, allowsRepoPrompt, matchesRepoPromptCall(update) else {
            let scope = allowsRepoPrompt ? "Context Builder only accepts RepoPrompt tools." : "This operation does not accept tool calls."
            violation = "Antigravity reported an unexpected tool call. \(scope) Check your CLI permissions for actions that may have already run."
            return violation
        }
        return nil
    }

    private mutating func matchesRepoPromptCall(_ update: [String: Any]) -> Bool {
        guard let kind = update["sessionUpdate"] as? String, kind == "tool_call" || kind == "tool_call_update",
              let id = update["toolCallId"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              update["toolCall"] == nil else { return false }
        let key = Data(id.utf8)
        let previous = openCalls[key]
        // A status-only update can follow an identified call. Never inherit across a
        // new call, a completed ID or a conflicting machine name.
        var name = kind == "tool_call_update" ? previous : nil
        for field in ["toolName", "name", "tool"] where update[field] != nil {
            guard let raw = update[field] as? String, let qualified = reportedName(raw),
                  name == nil || name == qualified else { return false }
            name = qualified
        }
        if let title = update["title"] as? String {
            let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let qualified = reportedName(label)
            // A display label can accompany a stable name. An explicit server
            // attribution must agree with it, including on a later update.
            let lowercase = label.lowercased()
            if qualified != nil || lowercase.hasPrefix("mcp_") || lowercase.hasPrefix("run mcp_") || label.contains(" (")
                || ACPRuntimeEventParsing.repoPromptToolName(from: ["title": label], toolNames: toolNames) != nil
            {
                guard let qualified, name == nil || name == qualified else { return false }
                name = qualified
            }
        }
        guard let name, previous == nil || previous == name else { return false }
        switch (update["status"] as? String)?.lowercased() {
        case "completed", "failed", "cancelled":
            openCalls.removeValue(forKey: key)
        default:
            guard previous != nil || openCalls.count < 256 else { return false }
            openCalls[key] = name
        }
        return true
    }

    /// Check the actual server before generic normalization can coalesce aliases
    /// used by other providers. A plain native tool such as read_file is ambiguous.
    private func reportedName(_ raw: String) -> String? {
        let server = RepoPromptMCPServerConfiguration.defaultServerName
        let name: String
        if let prefix = ["mcp_\(server)_", "mcp__\(server)__", "Run mcp_\(server)_"].first(where: { raw.hasPrefix($0) }) {
            name = String(raw.dropFirst(prefix.count))
        } else if raw.hasSuffix(" (\(server))") {
            name = String(raw.dropLast(server.count + 3))
        } else if raw.hasPrefix("\(server)-") {
            name = String(raw.dropFirst(server.count + 1).prefix { $0 != ":" })
        } else {
            return nil
        }
        guard let canonical = toolNames.canonicalRepoPromptToolName(name),
              canonical == name || (canonical == "ask_user" && name == "ask_user_question") else { return nil }
        return canonical
    }
}
