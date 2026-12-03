import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess

/// Devin provider for non-agent use (chat, Oracle, AI queries).
///
/// Runs each request on a fresh, private, tool-less `devin acp` controller rooted in a
/// disposable `0700` workspace with an isolated `DEVIN_SESSIONS_DIR`. Streams reasoning
/// and answer deltas as they arrive, emits child-attested transport liveness during silent
/// intervals, and performs at most one same-session continuation using bounded captured
/// working notes when Devin ends the first turn with a strictly recognized retryable
/// `empty_response` before any answer text has been produced.
package final class DevinCLIProvider: AIProvider {
    /// Interactive chat/Oracle streams enforce a 10 s post-content inactivity grace
    /// (`OracleViewModel.postContentGrace`), so child-attested transport liveness must
    /// tick faster than 10 s to avoid cancelling bursty live Devin ACP answers mid-turn.
    package static let defaultLivenessHeartbeatInterval: TimeInterval = 5

    private let host: any DevinCLIHost
    private let config: DevinAgentConfig
    private let launchResolver: DevinACPLaunchResolver
    private let requestTimeout: TimeInterval
    private let livenessHeartbeatInterval: TimeInterval
    private let maxNotesBytes: Int
    private let registry = DevinOracleRequestRegistry()

    package init(
        host: any DevinCLIHost,
        config: DevinAgentConfig,
        launchResolver: DevinACPLaunchResolver,
        requestTimeout: TimeInterval = 6000,
        livenessHeartbeatInterval: TimeInterval = DevinCLIProvider.defaultLivenessHeartbeatInterval,
        maxNotesBytes: Int = BoundedUTF8SuffixBuffer.defaultMaxBytes
    ) {
        self.host = host
        self.config = config
        self.launchResolver = launchResolver
        self.requestTimeout = requestTimeout
        self.livenessHeartbeatInterval = livenessHeartbeatInterval
        self.maxNotesBytes = maxNotesBytes
    }

    #if DEBUG
        package static func test_makeAgentMessage(from message: RepoPromptDomainRuntime.AIMessage) -> AgentMessage {
            makeAgentMessage(from: message)
        }

        package func test_makeOracleConfig(modelName: String?) -> DevinAgentConfig {
            Self.makeOracleConfig(from: config, modelName: modelName)
        }
    #endif

    static func makeOracleConfig(from base: DevinAgentConfig, modelName: String?) -> DevinAgentConfig {
        DevinAgentConfig(
            commandName: base.commandName,
            additionalPathHints: base.additionalPathHints,
            enableDebugLogging: base.enableDebugLogging,
            includeRepoPromptMCPServer: false,
            modelString: modelName
        )
    }

    package func streamMessage(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens _: Int? = nil
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let requestID = UUID()
        let handle = DevinOracleRequestHandle(requestTimeout: requestTimeout)
        let modelName = host.modelName(for: model)
        return AsyncThrowingStream { continuation in
            let request = DevinOracleACPRequest(
                requestID: requestID,
                message: aiMessage,
                modelName: modelName,
                host: host,
                config: config,
                launchResolver: launchResolver,
                requestTimeout: requestTimeout,
                livenessHeartbeatInterval: livenessHeartbeatInterval,
                maxNotesBytes: maxNotesBytes,
                handle: handle,
                continuation: continuation
            )

            let admitted = registry.start(id: requestID, handle: handle) { [registry] in
                Task {
                    defer { registry.unregister(id: requestID) }
                    await request.run()
                }
            }
            guard admitted else {
                continuation.finish(throwing: CancellationError())
                return
            }

            continuation.onTermination = { termination in
                guard case .cancelled = termination else { return }
                handle.cancel()
            }
        }
    }

    package func completeMessage(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int? = nil
    ) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let stream = try await streamMessage(aiMessage, model: model, maxTokens: maxTokens)
        var text = ""
        var promptTokens: Int?
        var completionTokens: Int?
        var cost: Double?
        var outcome: AIProviderCompletionOutcome?

        for try await result in stream {
            if let value = result.promptTokens { promptTokens = value }
            if let value = result.completionTokens { completionTokens = value }
            if let value = result.cost { cost = value }
            switch result.type {
            case "content":
                text += result.text ?? ""
            case "message_stop":
                outcome = .completed
            case AIStreamResult.incompleteType:
                let reason = result.stopReason?.trimmingCharacters(in: .whitespacesAndNewlines)
                outcome = .incomplete(reason: (reason?.isEmpty == false ? reason! : "missing_stop_reason"))
            default:
                continue
            }
        }

        try Task.checkCancellation()
        guard let outcome else {
            throw AIProviderError.invalidResponse(detail: "Devin stream ended without reporting completion")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if case let .incomplete(reason) = outcome {
                throw AIProviderError.invalidResponse(detail: "Devin returned no completion (\(reason))")
            }
            throw AIProviderError.invalidResponse(detail: "Devin returned no completion")
        }
        return RepoPromptDomainRuntime.AICompletionResult(
            text: text,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cost: cost,
            completionOutcome: outcome
        )
    }

    package func dispose() async {
        await registry.disposeAll()
    }

    static let noToolsInstruction = "Do not use any tools, function calls, MCP servers, external commands, or workspace files. Return one final text answer only; preserve Markdown when useful."

    static func makeAgentMessage(from message: RepoPromptDomainRuntime.AIMessage) -> AgentMessage {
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

    static func conversationText(from message: RepoPromptDomainRuntime.AIMessage) -> String {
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
}
