import Foundation
import RepoPromptAIContracts

private actor OracleHeadlessCleanupHandleBox {
    private var handle: ProviderConversationCleanupHandle?

    func update(_ handle: ProviderConversationCleanupHandle) {
        self.handle = handle
    }

    func current() -> ProviderConversationCleanupHandle? {
        handle
    }
}

/// Owns provider stream execution and cleanup for captured Oracle requests.
@MainActor
final class OracleHeadlessRuntime {
    struct Output {
        let text: String
        let tokenInfo: ChatTokenInfo
        let providerCleanupHandle: ProviderConversationCleanupHandle?
    }

    typealias SendPrompt = (
        _ message: AIMessage,
        _ model: AIModel
    ) async throws -> (
        id: ChatStreamID,
        stream: AsyncThrowingStream<ChatStreamOutput, Error>
    )
    typealias CancelStream = (_ id: ChatStreamID) async -> Void
    typealias CleanupConversation = (
        _ handle: ProviderConversationCleanupHandle,
        _ model: AIModel
    ) async -> Void

    private let sendPrompt: SendPrompt
    private let waitForProducer: (ChatStreamID) async -> Void
    private let cancelStream: CancelStream
    private let cleanupConversation: CleanupConversation
    private let timeout: Duration
    private var streamIDsByTabID: [UUID: ChatStreamID] = [:]

    convenience init(aiQueriesService: AIQueriesService) {
        self.init(
            sendPrompt: { message, model in
                try await aiQueriesService.sendPrompt(message, model: model)
            },
            cancelStream: { streamID in
                await aiQueriesService.cancelStream(id: streamID)
            },
            waitForProducer: { await aiQueriesService.waitForProducer(id: $0) },
            cleanupConversation: { handle, model in
                let outcome = await aiQueriesService.cleanupProviderConversation(
                    handle: handle,
                    model: model,
                    action: .delete
                )
                #if DEBUG
                    print(
                        "[OracleHeadlessRuntime] provider conversation cleanup action=delete " +
                            "provider=\(handle.provider) status=\(outcome.status) " +
                            "message=\(outcome.message ?? "")"
                    )
                #endif
            }
        )
    }

    init(
        sendPrompt: @escaping SendPrompt,
        cancelStream: @escaping CancelStream,
        waitForProducer: @escaping (ChatStreamID) async -> Void = { _ in },
        cleanupConversation: @escaping CleanupConversation,
        timeout: Duration = .seconds(4 * 60 * 60)
    ) {
        self.sendPrompt = sendPrompt
        self.waitForProducer = waitForProducer
        self.cancelStream = cancelStream
        self.cleanupConversation = cleanupConversation
        self.timeout = timeout
    }

    func execute(
        message: AIMessage,
        model: AIModel,
        tabID: UUID,
        completionPolicy: OracleResponseCompletionPolicy,
        onDelta: (@Sendable (String) async -> Void)? = nil,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> Output {
        try Task.checkCancellation()

        let (streamID, stream) = try await sendPrompt(message, model)
        let cleanupHandleBox = OracleHeadlessCleanupHandleBox()
        streamIDsByTabID[tabID] = streamID
        defer {
            if streamIDsByTabID[tabID] == streamID { streamIDsByTabID.removeValue(forKey: tabID) }
        }

        let timeout = timeout
        // An aborted owner (for example an Agent Mode thread stopped mid context_builder
        // follow-up) must terminate the provider stream explicitly. Relying on the iterator
        // being dropped leaves the upstream request running until the provider finishes (#26).
        do {
            let (finalText, _, finalTokenInfo, providerCleanupHandle, terminalOutcome, streamEndDiagnostics) = try await withThrowingTaskGroup(
                of: (String, String, ChatTokenInfo, ProviderConversationCleanupHandle?, ChatStreamTerminalOutcome?, ProviderStreamEndDiagnostics?).self
            ) { group in
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw ChatToolError.internalError("Stream timed out before completion.")
                }

                group.addTask { [stream, onProgress, cleanupHandleBox] in
                    var accumulatedText = ""
                    var accumulatedReasoning = ""
                    var tokens = ChatTokenInfo()
                    var cleanupHandle: ProviderConversationCleanupHandle?
                    var terminalOutcome: ChatStreamTerminalOutcome?
                    var streamEndDiagnostics: ProviderStreamEndDiagnostics?
                    var iterator = stream.makeAsyncIterator()

                    while let chunk = try await iterator.next() {
                        if let diagnostics = chunk.streamEndDiagnostics {
                            streamEndDiagnostics = diagnostics
                            continue
                        }
                        if chunk.isTransportActivity,
                           chunk.text.isEmpty,
                           chunk.reasoning?.isEmpty ?? true,
                           chunk.tokens.promptTokens == nil,
                           chunk.tokens.completionTokens == nil,
                           chunk.tokens.cost == nil,
                           chunk.cleanupHandle == nil,
                           chunk.terminalOutcome == nil
                        {
                            continue
                        }
                        accumulatedText += chunk.text
                        if let reasoning = chunk.reasoning, !reasoning.isEmpty {
                            accumulatedReasoning += reasoning
                            accumulatedReasoning = ReasoningTextFormatter.normalize(accumulatedReasoning)
                        }
                        if chunk.tokens.promptTokens != nil ||
                            chunk.tokens.completionTokens != nil ||
                            chunk.tokens.cost != nil
                        {
                            tokens = chunk.tokens
                        }
                        if let handle = chunk.cleanupHandle {
                            cleanupHandle = handle
                            await cleanupHandleBox.update(handle)
                        }
                        if let onDelta, !chunk.text.isEmpty { await onDelta(chunk.text) }
                        if let onProgress {
                            let text = accumulatedText
                            let reasoning = accumulatedReasoning.isEmpty ? nil : accumulatedReasoning
                            await MainActor.run { onProgress(text, reasoning) }
                        }
                        if let outcome = chunk.terminalOutcome {
                            terminalOutcome = outcome
                            break
                        }
                    }
                    return (
                        accumulatedText,
                        accumulatedReasoning,
                        tokens,
                        cleanupHandle,
                        terminalOutcome,
                        streamEndDiagnostics
                    )
                }

                let result = try await group.next()!
                group.cancelAll()
                return result
            }
            // `AsyncThrowingStream.next()` yields `nil` on cancellation, so an aborted run must
            // surface as cancellation here rather than as a provider-incomplete failure.
            try Task.checkCancellation()

            if completionPolicy == .providerCompleted {
                switch terminalOutcome {
                case .completed:
                    break
                case let .incomplete(reason):
                    throw OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason)
                case nil:
                    throw OracleContextBuilderCompletionError.streamEndedWithoutProviderCompletion(diagnostics: streamEndDiagnostics)
                }
            }

            let trimmedResponse = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedResponse.isEmpty else {
                if completionPolicy == .providerCompleted {
                    throw OracleContextBuilderCompletionError.emptyProcessedContent
                }
                throw ChatToolError.internalError("Request produced no content.")
            }

            await waitForProducer(streamID)
            try Task.checkCancellation()
            return Output(
                text: trimmedResponse,
                tokenInfo: finalTokenInfo,
                providerCleanupHandle: providerCleanupHandle
            )
        } catch {
            // Cancellation terminates the iterator. Join upstream cancellation and provider
            // cleanup here so a host drain cannot release the settings owner underneath them.
            if streamIDsByTabID[tabID] == streamID {
                await cancelStream(for: tabID)
            }
            await waitForProducer(streamID)
            await cleanup(cleanupHandleBox.current(), model: model)
            throw error
        }
    }

    func hasActiveStream(for tabID: UUID) -> Bool {
        streamIDsByTabID[tabID] != nil
    }

    func cancelStream(for tabID: UUID) async {
        guard let streamID = streamIDsByTabID.removeValue(forKey: tabID) else { return }
        await cancelStream(streamID)
        await waitForProducer(streamID)
    }

    func cancelAllStreams() async {
        let streamIDs = Array(streamIDsByTabID.values)
        streamIDsByTabID.removeAll(keepingCapacity: false)
        for streamID in streamIDs {
            await cancelStream(streamID)
            await waitForProducer(streamID)
        }
    }

    func cleanup(
        _ handle: ProviderConversationCleanupHandle?,
        model: AIModel
    ) async {
        guard let handle else { return }
        await cleanupConversation(handle, model)
    }
}

enum OracleResponseCompletionPolicy: Equatable {
    case interactive
    case providerCompleted
}

enum OracleMessageFinalizationOutcome: Equatable {
    case providerCompleted
    case providerTerminatedIncomplete(reason: String)
    case streamEndedWithoutProviderCompletion(diagnostics: ProviderStreamEndDiagnostics?)
    case interactiveWatchdog
    case cancelled
    case failed(message: String)
}

enum OracleContextBuilderCompletionError: LocalizedError, Equatable {
    case missingExactQuery
    case missingFinalizationOutcome
    case providerTerminatedIncomplete(reason: String)
    case streamEndedWithoutProviderCompletion(diagnostics: ProviderStreamEndDiagnostics?)
    case interactiveWatchdogFinalization
    case providerStreamFailed(message: String)
    case emptyProcessedContent

    var errorDescription: String? {
        switch self {
        case .missingExactQuery:
            "The exact Context Builder query could not be found."
        case .missingFinalizationOutcome:
            "The Context Builder query finalized without a terminal outcome."
        case let .providerTerminatedIncomplete(reason):
            "The provider ended the response before successful completion (reason: \(reason))."
        case let .streamEndedWithoutProviderCompletion(diagnostics):
            if let diagnostics {
                "The provider stream ended before reporting completion (\(diagnostics.summary))."
            } else {
                "The provider stream ended before reporting completion."
            }
        case .interactiveWatchdogFinalization:
            "The Context Builder query was finalized by the interactive inactivity watchdog."
        case let .providerStreamFailed(message):
            message
        case .emptyProcessedContent:
            "The Oracle query completed without a response."
        }
    }
}
