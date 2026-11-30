import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess

/// Devin provider for non-agent use (chat, Oracle, AI queries).
///
/// Text-only requests use the sandboxed one-shot `devin -p` CLI. Requests that carry
/// transient images are routed through `devin acp`, the only Devin transport with an
/// image channel (`promptCapabilities.image`); the one-shot CLI has no attachment input.
package final class DevinCLIProvider: AIProvider {
    package typealias HeadlessProviderFactory = @Sendable (_ config: DevinAgentConfig, _ workspacePath: String?) -> DevinACPHeadlessAgentProvider

    private let host: any DevinCLIHost
    private let config: DevinAgentConfig
    private let launchResolver: DevinACPLaunchResolver
    private let requestTimeout: TimeInterval
    private let livenessHeartbeatInterval: TimeInterval
    private let now: @Sendable () -> ContinuousClock.Instant
    private let headlessProviderFactory: HeadlessProviderFactory
    private let activeRuns = ActiveDevinOneShotRunStore()

    package init(
        host: any DevinCLIHost,
        config: DevinAgentConfig,
        launchResolver: DevinACPLaunchResolver,
        requestTimeout: TimeInterval = 6000,
        livenessHeartbeatInterval: TimeInterval = ProviderTransportActivity.pendingCompletionHeartbeatInterval,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        headlessProviderFactory: @escaping HeadlessProviderFactory
    ) {
        self.host = host
        self.config = config
        self.launchResolver = launchResolver
        self.requestTimeout = requestTimeout
        self.livenessHeartbeatInterval = livenessHeartbeatInterval
        self.now = now
        self.headlessProviderFactory = headlessProviderFactory
    }

    #if DEBUG
        package static func test_arguments(modelName: String?, promptFilePath: String, isDefaultModel: (String) -> Bool) -> [String] {
            DevinOneShotCLIOptions(modelName: modelName, promptFilePath: promptFilePath).toTokens(isDefaultModel: isDefaultModel)
        }

        package static func test_promptText(from message: RepoPromptDomainRuntime.AIMessage) -> String {
            promptText(from: message)
        }

        package static func test_makeImageAgentMessage(from message: RepoPromptDomainRuntime.AIMessage) -> AgentMessage {
            makeImageAgentMessage(from: message)
        }

        package func test_makeImageHeadlessConfig(modelName: String?) -> DevinAgentConfig {
            makeImageHeadlessConfig(modelName: modelName)
        }
    #endif

    package func streamMessage(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens _: Int? = nil
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let runID = UUID()
        return AsyncThrowingStream { continuation in
            let task = Task { [self] in
                defer { activeRuns.remove(runID) }
                do {
                    let modelName = host.modelName(for: model)
                    if aiMessage.attachments.isEmpty {
                        let text = try await runOneShot(aiMessage, modelName: modelName) {
                            if case .terminated = continuation.yield(ProviderTransportActivity.result()) {
                                return false
                            }
                            return true
                        }
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: text))
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil))
                    } else {
                        try await runImageRequestThroughACP(
                            aiMessage,
                            modelName: modelName,
                            continuation: continuation
                        )
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            activeRuns.insert(task, for: runID)
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    package func completeMessage(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int? = nil
    ) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let stream = try await streamMessage(aiMessage, model: model, maxTokens: maxTokens)
        var text = ""
        var finalContent: String?
        for try await result in stream {
            switch result.type {
            case "content":
                text += result.text ?? ""
            case "final_content":
                if let value = result.text, !value.isEmpty { finalContent = value }
            default:
                continue
            }
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let finalContent {
            text = finalContent
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIProviderError.invalidResponse(detail: "Devin returned no completion")
        }
        return RepoPromptDomainRuntime.AICompletionResult(text: text)
    }

    package func dispose() async {
        let tasks = activeRuns.removeAll()
        tasks.forEach { $0.cancel() }
        for task in tasks {
            await task.value
        }
    }

    /// Streams one image-bearing request through a fresh, tool-less `devin acp` session
    /// rooted in a private temporary directory. Tool approvals are declined by the headless
    /// bridge, and the per-request timeout matches the one-shot path.
    private func runImageRequestThroughACP(
        _ message: RepoPromptDomainRuntime.AIMessage,
        modelName: String?,
        continuation: AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-devin-oracle-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let provider = headlessProviderFactory(makeImageHeadlessConfig(modelName: modelName), directory.path)
        let timeout = requestTimeout
        do {
            try await withTaskCancellationHandler {
                let upstream = try await provider.streamAgentMessage(
                    Self.makeImageAgentMessage(from: message),
                    runID: nil
                )
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await result in upstream {
                            continuation.yield(result)
                        }
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        throw AIProviderError.apiError(
                            source: NSError(
                                domain: "DevinCLI",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "Devin timed out after \(Int(timeout))s."]
                            )
                        )
                    }
                    try await group.next()
                    group.cancelAll()
                }
            } onCancel: {
                Task { await provider.dispose() }
            }
        } catch {
            await provider.dispose()
            throw error
        }
        await provider.dispose()
    }

    private func makeImageHeadlessConfig(modelName: String?) -> DevinAgentConfig {
        DevinAgentConfig(
            commandName: config.commandName,
            additionalPathHints: config.additionalPathHints,
            enableDebugLogging: config.enableDebugLogging,
            includeRepoPromptMCPServer: false,
            modelString: modelName
        )
    }

    private static func makeImageAgentMessage(from message: RepoPromptDomainRuntime.AIMessage) -> AgentMessage {
        let systemPrompt = message.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentMessage(
            systemPrompt: systemPrompt.isEmpty
                ? noToolsInstruction
                : systemPrompt + "\n\n" + noToolsInstruction,
            userMessage: conversationText(from: message),
            attachments: message.attachments,
            resumeSessionID: nil
        )
    }

    private func runOneShot(
        _ message: RepoPromptDomainRuntime.AIMessage,
        modelName: String?,
        reportTransportActivity: @escaping ProviderTransportHeartbeat.Report
    ) async throws -> String {
        try Task.checkCancellation()
        let support = try await launchResolver.probeSupport(for: config)
        guard case .supported = support else {
            throw AIProviderError.invalidConfiguration(
                detail: support.reason ?? "Devin CLI is not available."
            )
        }
        let launch: DevinACPResolvedLaunch
        do {
            launch = try launchResolver.resolvedLaunch(for: config)
        } catch {
            throw mapProcessError(error)
        }

        let prompt = Self.promptText(from: message)
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIProviderError.invalidResponse(detail: "Devin prompt is empty")
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-devin-oneshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let integration = try host.prepareIsolatedIntegration(
            workingDirectory: directory.path,
            sourceEnvironment: launch.environment
        )
        defer { host.cleanupIntegration(artifact: integration.cleanupArtifact) }

        let promptURL = directory.appendingPathComponent("prompt.md")
        try prompt.write(to: promptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: promptURL.path)

        let processConfig = CLIProcessConfiguration(
            command: launch.command,
            workingDirectory: directory.path,
            environment: launch.environment.merging(integration.environment) { _, overlay in overlay },
            environmentFilter: host.environmentFilter(explicitOverrides: integration.environment),
            additionalPaths: [],
            enableDebugLogging: config.enableDebugLogging,
            resolveCandidates: [(launch.command as NSString).lastPathComponent],
            shellLookupMode: .disabled
        )
        let runner = CLIProcessRunner(config: processConfig)
        // Liveness is attested only while the runner reports a spawned, unreaped child.
        // Pre-launch work above and any stall before spawn stay silent so the Context
        // Builder inactivity budget still bounds them.
        let heartbeat = ProviderTransportHeartbeat(
            interval: livenessHeartbeatInterval,
            report: reportTransportActivity
        )
        let result: CLIProcessRunner.Result
        let runStarted = now()
        do {
            try launch.executableIdentity.validateForTrustedPathLaunch(atPath: launch.command)
            result = try await runner.run(
                args: DevinOneShotCLIOptions(
                    modelName: modelName,
                    promptFilePath: promptURL.path
                ).toTokens(isDefaultModel: host.isDefaultModel),
                stdin: nil,
                outputMode: .none,
                timeout: requestTimeout,
                cancelChildOnTaskCancellation: true,
                onProcessStarted: { _ in heartbeat.start() },
                onProcessExited: { _ in await heartbeat.stop() }
            )
            await heartbeat.stop()
        } catch is CancellationError {
            await heartbeat.stop()
            throw CancellationError()
        } catch {
            await heartbeat.stop()
            throw mapProcessError(error)
        }

        if result.timedOut {
            throw runtimeError(
                code: Int(result.status),
                message: "Devin timed out after \(Int(requestTimeout))s."
            )
        }
        guard result.status == 0 else {
            let stderr = String(decoding: result.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let message = !stderr.isEmpty ? stderr : !stdout.isEmpty ? stdout : "Devin failed (exit \(result.status))."
            if DevinOneShotErrorOutput.reportsRetryableEmptyResponse(stderr)
                || DevinOneShotErrorOutput.reportsRetryableEmptyResponse(stdout)
            {
                // Devin's own text says "send a message to continue", which a finished
                // one-shot process cannot do. Nothing is retried here: a replay re-sends the
                // whole prompt and can take as long again.
                let seconds = Int((runStarted.duration(to: now()) / .seconds(1)).rounded())
                throw runtimeError(
                    code: Int(result.status),
                    message: "Devin ended this one-shot request without a response after running for \(seconds) s "
                        + "(it reported a retryable empty_response). Nothing was returned; run the request again."
                )
            }
            throw runtimeError(code: Int(result.status), message: message)
        }

        let text = String(decoding: result.stdout, as: UTF8.self)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIProviderError.invalidResponse(detail: "Devin returned no completion")
        }
        return text
    }

    private static let noToolsInstruction = "Do not use any tools, function calls, MCP servers, external commands, or workspace files. Return one final text answer only; preserve Markdown when useful."

    private static func promptText(from message: RepoPromptDomainRuntime.AIMessage) -> String {
        let systemPrompt = message.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return [systemPrompt, noToolsInstruction, conversationText(from: message)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private static func conversationText(from message: RepoPromptDomainRuntime.AIMessage) -> String {
        let tail = message.buildTail(embedSystemPrompt: false)
        var conversation = ""
        let lastUserIndex = message.conversationMessages.lastIndex { $0.role == .user }
        for (index, turn) in message.conversationMessages.enumerated() {
            var text = turn.content
            if turn.role == .user, index == lastUserIndex, !tail.isEmpty {
                text = tail + "\n\n" + text
            }
            if !conversation.isEmpty { conversation += "\n\n" }
            conversation += "\(turn.role == .user ? "User" : "Assistant"): \(text)"
        }
        if message.conversationMessages.isEmpty, !tail.isEmpty {
            conversation = "User: \(tail)"
        }
        return conversation
    }

    private func mapProcessError(_ error: Error) -> Error {
        if error is AIProviderError { return error }
        if let runnerError = error as? CLIProcessRunnerError,
           case .commandNotFound = runnerError
        {
            return AIProviderError.invalidConfiguration(
                detail: "Devin CLI was not found. Install Devin and ensure `devin` is on PATH."
            )
        }
        if error is DevinACPLaunchResolutionError || error is ExecutableFileIdentityError {
            return AIProviderError.invalidConfiguration(detail: error.localizedDescription)
        }
        return AIProviderError.apiError(source: error)
    }

    private func runtimeError(code: Int, message: String) -> Error {
        AIProviderError.apiError(
            source: NSError(
                domain: "DevinCLI",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        )
    }
}

/// Finds Devin's agent-error data object in `devin -p` output, which prints it as
/// `Error: <text>: <JSON object>` (possibly pretty-printed) among other diagnostic lines.
/// Detection anchors on the `"cognition.ai/errorKind"` key and parses only the JSON object that
/// encloses it, so free text alone never matches and surrounding lines are ignored.
private enum DevinOneShotErrorOutput {
    private static let errorKindKey = Array(#""cognition.ai/errorKind""#.utf8)

    static func reportsRetryableEmptyResponse(_ output: String) -> Bool {
        let bytes = Array(output.utf8)
        return bytes.ranges(of: errorKindKey).contains { key in
            guard let object = enclosingObject(of: key, in: bytes) else { return false }
            return DevinACPAgentProvider.isRetryableEmptyResponse(errorData: object)
        }
    }

    /// The innermost balanced `{…}` around `key`, if it parses as a JSON object. Balanced
    /// objects that close before the key are siblings and are skipped; an unbalanced or
    /// unparsable enclosing candidate ends the search because no outer one could parse either.
    private static func enclosingObject(of key: Range<Int>, in bytes: [UInt8]) -> [String: Any]? {
        var candidate = key.lowerBound
        while let open = bytes[..<candidate].lastIndex(of: UInt8(ascii: "{")) {
            candidate = open
            guard let close = matchingClose(from: open, in: bytes) else { return nil }
            guard close >= key.upperBound else { continue }
            return (try? JSONSerialization.jsonObject(with: Data(bytes[open ... close]))) as? [String: Any]
        }
        return nil
    }

    /// String-aware brace matching, so `{` or `}` inside JSON strings do not count. Byte-wise
    /// scanning is safe because UTF-8 multi-byte sequences never contain ASCII bytes.
    private static func matchingClose(from open: Int, in bytes: [UInt8]) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        for index in open ..< bytes.endIndex {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "{"):
                depth += 1
            case UInt8(ascii: "}"):
                depth -= 1
                if depth == 0 { return index }
            default:
                break
            }
        }
        return nil
    }
}

private struct DevinOneShotCLIOptions {
    let modelName: String?
    let promptFilePath: String

    func toTokens(isDefaultModel: (String) -> Bool) -> [String] {
        var tokens: [String] = []
        if let modelName = modelName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !modelName.isEmpty,
           !isDefaultModel(modelName)
        {
            tokens += ["--model", modelName]
        }
        tokens += [
            "--respect-workspace-trust", "false",
            "--permission-mode", "auto",
            "--prompt-file", promptFilePath,
            "-p"
        ]
        return tokens
    }
}

private final class ActiveDevinOneShotRunStore: @unchecked Sendable {
    private let lock = NSLock()
    private var acceptingRuns = true
    private var tasks: [UUID: Task<Void, Never>] = [:]

    func insert(_ task: Task<Void, Never>, for runID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard acceptingRuns else {
            task.cancel()
            return
        }
        tasks[runID] = task
    }

    func remove(_ runID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard acceptingRuns else { return }
        tasks.removeValue(forKey: runID)
    }

    func removeAll() -> [Task<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        acceptingRuns = false
        let current = Array(tasks.values)
        tasks.removeAll()
        return current
    }
}
