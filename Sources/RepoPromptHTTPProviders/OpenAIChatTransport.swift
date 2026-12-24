import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import SwiftOpenAI

/// The SDK exposes cached reads but not the cache-write count from OpenRouter.
struct ChatCompletionPayload<Value: Decodable>: Decodable {
    let value: Value
    let cacheWriteTokens: Int?

    private struct Usage: Decodable {
        struct Details: Decodable {
            let cacheWriteTokens: Int?

            enum CodingKeys: String, CodingKey {
                case cacheWriteTokens = "cache_write_tokens"
            }
        }

        let promptTokensDetails: Details?

        enum CodingKeys: String, CodingKey {
            case promptTokensDetails = "prompt_tokens_details"
        }
    }

    private enum Keys: String, CodingKey {
        case usage
    }

    init(from decoder: Decoder) throws {
        value = try Value(from: decoder)
        let container = try decoder.container(keyedBy: Keys.self)
        cacheWriteTokens = try container.decodeIfPresent(Usage.self, forKey: .usage)?.promptTokensDetails?.cacheWriteTokens
    }
}

enum OpenAIChatTransport {
    /// Keep request bodies and unrelated provider fields out of visible errors.
    static func responseError(status: Int, data: Data) -> APIError {
        let payload = String(decoding: data.prefix(16384), as: UTF8.self)
        let error = ProviderInBandStreamError.parse(payload: payload, isErrorEvent: false)
        let detail = error.map { " \($0.detail)" } ?? ""
        return .responseUnsuccessful(description: "status code \(status)\(detail)", statusCode: status)
    }

    static func isTransportActivityChunk(
        hasChoice: Bool,
        hasDelta: Bool,
        content: String?,
        reasoning: String?,
        role: String?,
        hasToolCalls: Bool,
        hasFunctionCall: Bool,
        refusal: String?,
        hasFinishReason: Bool,
        hasUsage: Bool
    ) -> Bool {
        let hasSemanticDelta = !(content?.isEmpty ?? true)
            || !(reasoning?.isEmpty ?? true)
            || role != nil
            || hasToolCalls
            || hasFunctionCall
            || !(refusal?.isEmpty ?? true)
        return hasChoice && hasDelta && !hasSemanticDelta && !hasFinishReason && !hasUsage
    }

    static func isTransportActivityChunk(_ result: ChatCompletionChunkObject) -> Bool {
        let choice = result.choices?.first
        let delta = choice?.delta
        return isTransportActivityChunk(
            hasChoice: choice != nil,
            hasDelta: delta != nil,
            content: delta?.content,
            reasoning: delta?.reasoningContent,
            role: delta?.role,
            hasToolCalls: delta?.toolCalls != nil,
            hasFunctionCall: delta?.functionCall != nil,
            refusal: delta?.refusal,
            hasFinishReason: choice?.finishReason != nil,
            hasUsage: result.usage != nil
        )
    }

    /// Sends `request` on the service's shared session and bridges the SSE body.
    ///
    /// Same transport and HTTP-status handling as SwiftOpenAI `fetchStream`, but parsed
    /// here so in-band errors (`event: error`, `{"error": …}`) fail the stream with the
    /// upstream message, and so an end-of-file without a finish reason reports
    /// count-only `ProviderStreamEndDiagnostics`.
    static func stream(
        service: OpenAIService,
        request: URLRequest
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let startedAt = ContinuousClock.now
        let session = service.session
        let decoder = service.decoder
        let (bytes, response) = try await session.bytes(for: request, delegate: session.delegate as? URLSessionTaskDelegate)
        guard let httpResponse = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw APIError.requestFailed(description: "Invalid HTTP response")
        }
        guard httpResponse.statusCode == 200 else {
            defer { bytes.task.cancel() }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count == 16384 { break }
            }
            throw responseError(status: httpResponse.statusCode, data: data)
        }

        return AsyncThrowingStream { continuation in
            let bridgeTask = Task {
                defer { bytes.task.cancel() }
                do {
                    var promptTokens: Int?
                    var completionTokens: Int?
                    var cacheReadTokens: Int?
                    var cacheCreationTokens: Int?
                    var cost: Double?
                    var observedCompletionOutcome: RepoPromptDomainRuntime.AIProviderCompletionOutcome?
                    var diagnostics = ProviderStreamEndDiagnosticsRecorder(startedAt: startedAt)
                    var events = ProviderSSEEventState()
                    let byteCounter = ProviderStreamByteCounter()

                    for try await line in ProviderSSELines(base: bytes, counter: byteCounter) {
                        // Check cancellation to exit promptly when consumer stops reading
                        if Task.isCancelled { break }
                        diagnostics.noteLine(line, isSSEField: ProviderSSELine.isField(line))

                        if events.consumeNonDataLine(line) { continue }
                        guard let payload = ProviderSSELine.value(of: "data", in: line) else { continue }
                        let isErrorEvent = events.takeIsErrorEvent()
                        if payload == "[DONE]" {
                            // Terminal: a server may keep the connection open after it.
                            diagnostics.noteDoneMarker()
                            break
                        }
                        diagnostics.noteDataEvent()
                        if let streamError = ProviderInBandStreamError.parse(payload: payload, isErrorEvent: isErrorEvent) {
                            throw AIProviderError.invalidResponse(detail: "The provider reported a stream error: \(streamError.detail)")
                        }

                        let decoded = try Self.decodeChatChunk(payload, decoder: decoder)
                        let result = decoded.value
                        let isKeepalive = Self.isTransportActivityChunk(result)
                        diagnostics.noteDecodedEvent(isKeepalive: isKeepalive)
                        if isKeepalive {
                            continuation.yield(
                                RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.transportActivityType, text: nil)
                            )
                            continue
                        }

                        let choice = result.choices?.first
                        let content = choice?.delta?.content ?? ""
                        let reasoning = choice?.delta?.reasoningContent ?? ""
                        let finishReason = choice?.finishReason

                        // Extract token usage from the final response chunk if available
                        if let usage = result.usage {
                            promptTokens = usage.promptTokens ?? promptTokens
                            completionTokens = usage.completionTokens ?? completionTokens
                            cacheReadTokens = usage.promptTokensDetails?.cachedTokens ?? cacheReadTokens
                            cacheCreationTokens = decoded.cacheWriteTokens ?? cacheCreationTokens
                            cost = usage.cost ?? cost
                        }

                        if !content.isEmpty || !reasoning.isEmpty {
                            diagnostics.noteContent()
                            continuation.yield(
                                RepoPromptDomainRuntime.AIStreamResult(type: "content", text: content, reasoning: reasoning, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens, cost: cost)
                            )
                        }
                        if let completionOutcome = openAIChatCompletionOutcome(finishReason) {
                            diagnostics.noteFinishReason()
                            observedCompletionOutcome = completionOutcome
                        }
                    }
                    switch observedCompletionOutcome {
                    case .completed:
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens, cost: cost))
                    case let .incomplete(reason):
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens, cost: cost, stopReason: reason))
                    case nil:
                        // No outcome is invented; callers keep their own completion policy.
                        if !Task.isCancelled {
                            continuation.yield(.streamEnd(diagnostics.diagnostics(byteCount: byteCounter.count)))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // Propagate cancellation when consumer stops reading the stream
            continuation.onTermination = { _ in bridgeTask.cancel() }
        }
    }

    /// Decodes one chunk with the error mapping SwiftOpenAI `fetchStream` uses.
    private static func decodeChatChunk(_ payload: Substring, decoder: JSONDecoder) throws -> ChatCompletionPayload<ChatCompletionChunkObject> {
        do {
            return try decoder.decode(ChatCompletionPayload<ChatCompletionChunkObject>.self, from: Data(payload.utf8))
        } catch let DecodingError.keyNotFound(key, context) {
            throw APIError.dataCouldNotBeReadMissingData(
                description: "Key '\(key.stringValue)' not found: \(context.debugDescription)codingPath: \(context.codingPath)"
            )
        }
    }
}
