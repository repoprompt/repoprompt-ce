import Foundation
import os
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

private actor OracleProgressCoalescer {
    private let interval: Duration
    private let onProgress: @MainActor @Sendable (_ text: String, _ reasoning: String?) -> Void
    private var isClosed = false
    private var didEmit = false
    private var lastEmitAt: ContinuousClock.Instant = .now
    private var pendingText: String?
    private var pendingReasoning: String?
    private var scheduledFlushTask: Task<Void, Never>?
    private var inFlightEmitTask: Task<Void, Never>?

    init(
        interval: Duration,
        onProgress: @escaping @MainActor @Sendable (_ text: String, _ reasoning: String?) -> Void
    ) {
        self.interval = interval
        self.onProgress = onProgress
    }

    func submit(text: String, reasoning: String, isTerminal: Bool) async {
        guard !isClosed else { return }
        let now = ContinuousClock.now
        let shouldEmitImmediately = !didEmit
            || isTerminal
            || (now - lastEmitAt) >= interval
        if shouldEmitImmediately {
            scheduledFlushTask?.cancel()
            scheduledFlushTask = nil
            pendingText = nil
            pendingReasoning = nil
            await emit(text: text, rawReasoning: reasoning, at: now)
        } else {
            pendingText = text
            pendingReasoning = reasoning
            if scheduledFlushTask == nil {
                let elapsed = now - lastEmitAt
                let remaining = elapsed < interval ? (interval - elapsed) : .zero
                scheduledFlushTask = Task { [weak self] in
                    if remaining > .zero {
                        try? await Task.sleep(for: remaining)
                    }
                    guard !Task.isCancelled else { return }
                    await self?.flushPendingFromTimer()
                }
            }
        }
    }

    func finish(flushPending: Bool) async {
        scheduledFlushTask?.cancel()
        scheduledFlushTask = nil
        while let pending = inFlightEmitTask {
            await pending.value
        }
        if flushPending, !isClosed, !Task.isCancelled, let text = pendingText {
            let reasoning = pendingReasoning ?? ""
            pendingText = nil
            pendingReasoning = nil
            await emit(text: text, rawReasoning: reasoning, at: .now)
        } else {
            pendingText = nil
            pendingReasoning = nil
        }
        isClosed = true
    }

    private func flushPendingFromTimer() async {
        scheduledFlushTask = nil
        guard !isClosed, !Task.isCancelled, let text = pendingText else { return }
        let reasoning = pendingReasoning ?? ""
        pendingText = nil
        pendingReasoning = nil
        await emit(text: text, rawReasoning: reasoning, at: .now)
    }

    private func emit(text: String, rawReasoning: String, at timestamp: ContinuousClock.Instant) async {
        while let previous = inFlightEmitTask {
            await previous.value
        }
        guard !isClosed else { return }
        didEmit = true
        lastEmitAt = timestamp
        let normalizedReasoning: String? = rawReasoning.isEmpty
            ? nil
            : ReasoningTextFormatter.normalize(rawReasoning)
        let callback = onProgress
        let task = Task { @MainActor in
            callback(text, normalizedReasoning)
        }
        inFlightEmitTask = task
        await task.value
        if inFlightEmitTask == task {
            inFlightEmitTask = nil
        }
    }
}

/// Owns provider stream execution and cleanup for captured Oracle requests off the main actor.
final class OracleHeadlessRuntime: @unchecked Sendable {
    struct Output {
        let text: String
        let tokenInfo: ChatTokenInfo
        let providerCleanupHandle: ProviderConversationCleanupHandle?
    }

    typealias SendPrompt = @Sendable (
        _ message: AIMessage,
        _ model: AIModel
    ) async throws -> (
        id: ChatStreamID,
        stream: AsyncThrowingStream<ChatStreamOutput, Error>
    )
    typealias CancelStream = @Sendable (_ id: ChatStreamID) async -> Void
    typealias CleanupConversation = @Sendable (
        _ handle: ProviderConversationCleanupHandle,
        _ model: AIModel
    ) async -> Void

    private let sendPrompt: SendPrompt
    private let waitForProducer: @Sendable (ChatStreamID) async -> Void
    private let cancelStream: CancelStream
    private let cleanupConversation: CleanupConversation
    private let timeout: Duration
    private let progressThrottleInterval: Duration
    private let streamIDsLock = OSAllocatedUnfairLock<[UUID: ChatStreamID]>(initialState: [:])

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
        waitForProducer: @escaping @Sendable (ChatStreamID) async -> Void = { _ in },
        cleanupConversation: @escaping CleanupConversation,
        timeout: Duration = .seconds(4 * 60 * 60),
        progressThrottleInterval: Duration = .milliseconds(33)
    ) {
        self.sendPrompt = sendPrompt
        self.waitForProducer = waitForProducer
        self.cancelStream = cancelStream
        self.cleanupConversation = cleanupConversation
        self.timeout = timeout
        self.progressThrottleInterval = progressThrottleInterval
    }

    @concurrent
    func execute(
        message: AIMessage,
        model: AIModel,
        tabID: UUID,
        completionPolicy: OracleResponseCompletionPolicy,
        onDelta: (@Sendable (String) async -> Void)? = nil,
        onProgress: (@MainActor @Sendable (_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> Output {
        try Task.checkCancellation()

        let (streamID, stream) = try await sendPrompt(message, model)
        let cleanupHandleBox = OracleHeadlessCleanupHandleBox()
        streamIDsLock.withLock { $0[tabID] = streamID }
        defer {
            streamIDsLock.withLock { ids in
                if ids[tabID] == streamID { ids.removeValue(forKey: tabID) }
            }
        }

        let timeout = timeout
        let progressThrottleInterval = progressThrottleInterval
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

                group.addTask { [stream, onProgress, cleanupHandleBox, progressThrottleInterval] in
                    var accumulatedText = ""
                    var accumulatedReasoning = ""
                    var tokens = ChatTokenInfo()
                    var cleanupHandle: ProviderConversationCleanupHandle?
                    var terminalOutcome: ChatStreamTerminalOutcome?
                    var streamEndDiagnostics: ProviderStreamEndDiagnostics?
                    var iterator = stream.makeAsyncIterator()
                    let progressCoalescer = onProgress.map {
                        OracleProgressCoalescer(interval: progressThrottleInterval, onProgress: $0)
                    }

                    do {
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
                            if progressCoalescer != nil, let reasoning = chunk.reasoning, !reasoning.isEmpty {
                                accumulatedReasoning += reasoning
                            }
                            if chunk.tokens.hasUsage {
                                tokens = chunk.tokens
                            }
                            if let handle = chunk.cleanupHandle {
                                cleanupHandle = handle
                                await cleanupHandleBox.update(handle)
                            }
                            if let onDelta, !chunk.text.isEmpty { await onDelta(chunk.text) }
                            let isTerminal = chunk.terminalOutcome != nil
                            if let progressCoalescer {
                                await progressCoalescer.submit(
                                    text: accumulatedText,
                                    reasoning: accumulatedReasoning,
                                    isTerminal: isTerminal
                                )
                            }
                            if let outcome = chunk.terminalOutcome {
                                terminalOutcome = outcome
                                break
                            }
                        }
                        await progressCoalescer?.finish(flushPending: !Task.isCancelled)
                    } catch {
                        await progressCoalescer?.finish(flushPending: false)
                        throw error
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
            if streamIDsLock.withLock({ $0[tabID] == streamID }) {
                await cancelStream(for: tabID)
            }
            await waitForProducer(streamID)
            await cleanup(cleanupHandleBox.current(), model: model)
            throw error
        }
    }

    func hasActiveStream(for tabID: UUID) -> Bool {
        streamIDsLock.withLock { $0[tabID] != nil }
    }

    @concurrent
    func cancelStream(for tabID: UUID) async {
        guard let streamID = streamIDsLock.withLock({ $0.removeValue(forKey: tabID) }) else { return }
        await cancelStream(streamID)
        await waitForProducer(streamID)
    }

    @concurrent
    func cancelAllStreams() async {
        let streamIDs = streamIDsLock.withLock { ids -> [ChatStreamID] in
            let values = Array(ids.values)
            ids.removeAll(keepingCapacity: false)
            return values
        }
        for streamID in streamIDs {
            await cancelStream(streamID)
            await waitForProducer(streamID)
        }
    }

    @concurrent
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
