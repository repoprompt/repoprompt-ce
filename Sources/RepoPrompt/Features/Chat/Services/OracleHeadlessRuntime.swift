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
    private var text = ""
    private var reasoning = ""
    private var nextEmission: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    private var delivery: Task<Void, Never>?

    init(
        interval: Duration,
        onProgress: @escaping @MainActor @Sendable (_ text: String, _ reasoning: String?) -> Void
    ) {
        self.interval = interval
        self.onProgress = onProgress
    }

    func submit(_ chunk: ChatStreamOutput) async {
        // Retain deltas between frames. Holding a copy of the growing output on every
        // token would force the stream reader to copy its entire string on every append.
        text += chunk.text
        if let delta = chunk.reasoning { reasoning += delta }
        guard chunk.terminalOutcome == nil, let nextEmission, ContinuousClock.now < nextEmission else {
            timer?.cancel()
            timer = nil
            await emit()
            return
        }
        guard timer == nil else { return }
        timer = Task { [weak self] in
            do {
                try await Task.sleep(until: nextEmission, clock: .continuous)
            } catch {
                return
            }
            await self?.flushFromTimer()
        }
    }

    /// Only the stream reader calls submit and finish. Join the last accepted frame before
    /// returning or throwing so a group lane can retain its complete partial response.
    func finish() async {
        if let timer {
            timer.cancel()
            self.timer = nil
            await emit()
        } else {
            await delivery?.value
        }
    }

    private func flushFromTimer() async {
        // Check on the actor, before touching a possible replacement timer.
        guard !Task.isCancelled else { return }
        timer = nil
        await emit()
    }

    private func emit() async {
        nextEmission = ContinuousClock.now.advanced(by: interval)
        let normalized = reasoning.isEmpty ? nil : ReasoningTextFormatter.normalize(reasoning)
        // Install the successor before suspending. A timer, a terminal chunk and finish
        // can overlap while the main actor is busy, but callbacks must remain ordered.
        let previous = delivery
        let task = Task { @MainActor [text, onProgress] in
            await previous?.value
            onProgress(text, normalized)
        }
        delivery = task
        await task.value
        if delivery == task { delivery = nil }
    }
}

/// Owns provider stream execution and cleanup for captured Oracle requests off the main actor.
final class OracleHeadlessRuntime: Sendable {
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
    private let streamIDsByTab = OSAllocatedUnfairLock<[UUID: Set<ChatStreamID>]>(initialState: [:])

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
        _ = streamIDsByTab.withLock { $0[tabID, default: []].insert(streamID) }
        defer { unregister(streamID, for: tabID) }

        let timeout = timeout
        let progressThrottleInterval = progressThrottleInterval
        // An aborted owner (for example an Agent Mode thread stopped mid context_builder
        // follow-up) must terminate the provider stream explicitly. Relying on the iterator
        // being dropped leaves the upstream request running until the provider finishes (#26).
        do {
            let (finalText, finalTokenInfo, providerCleanupHandle, terminalOutcome, streamEndDiagnostics) = try await withThrowingTaskGroup(
                of: (String, ChatTokenInfo, ProviderConversationCleanupHandle?, ChatStreamTerminalOutcome?, ProviderStreamEndDiagnostics?).self
            ) { group in
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw ChatToolError.internalError("Stream timed out before completion.")
                }

                group.addTask { [stream, onProgress, cleanupHandleBox, progressThrottleInterval] in
                    var accumulatedText = ""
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
                            if let handle = chunk.cleanupHandle {
                                cleanupHandle = handle
                                await cleanupHandleBox.update(handle)
                            }
                            try Task.checkCancellation()
                            accumulatedText += chunk.text
                            if chunk.tokens.hasUsage {
                                tokens = chunk.tokens
                            }
                            if let onDelta, !chunk.text.isEmpty { await onDelta(chunk.text) }
                            await progressCoalescer?.submit(chunk)
                            if let outcome = chunk.terminalOutcome {
                                terminalOutcome = outcome
                                break
                            }
                        }
                        await progressCoalescer?.finish()
                    } catch {
                        await progressCoalescer?.finish()
                        throw error
                    }
                    return (
                        accumulatedText,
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
            if unregister(streamID, for: tabID) { await cancelStream(streamID) }
            await waitForProducer(streamID)
            await cleanup(cleanupHandleBox.current(), model: model)
            throw error
        }
    }

    /// A replacement may start on the same compose tab before its predecessor unwinds.
    /// Claim only this execution's cancellation.
    @discardableResult
    private func unregister(_ streamID: ChatStreamID, for tabID: UUID) -> Bool {
        streamIDsByTab.withLock { ids in
            guard ids[tabID]?.remove(streamID) != nil else { return false }
            if ids[tabID]?.isEmpty == true { ids.removeValue(forKey: tabID) }
            return true
        }
    }

    func hasActiveStream(for tabID: UUID) -> Bool {
        streamIDsByTab.withLock { $0[tabID] != nil }
    }

    @concurrent
    func cancelStream(for tabID: UUID) async {
        let streamIDs = streamIDsByTab.withLock { $0.removeValue(forKey: tabID) ?? [] }
        await cancelAndJoin(Array(streamIDs))
    }

    @concurrent
    func cancelAllStreams() async {
        let streamIDs = streamIDsByTab.withLock { ids -> [ChatStreamID] in
            let values = Array(ids.values.joined())
            ids.removeAll(keepingCapacity: false)
            return values
        }
        await cancelAndJoin(streamIDs)
    }

    private func cancelAndJoin(_ streamIDs: [ChatStreamID]) async {
        for id in streamIDs {
            await cancelStream(id)
        }
        for id in streamIDs {
            await waitForProducer(id)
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
