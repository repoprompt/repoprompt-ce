import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import SwiftOpenAI

package func openAIChatCompletionOutcome(_ finishReason: IntOrStringValue?) -> RepoPromptDomainRuntime.AIProviderCompletionOutcome? {
    guard let finishReason else { return nil }
    switch finishReason {
    case .string("stop"):
        return .completed
    case let .string(reason):
        return .incomplete(reason: reason)
    case let .int(reason):
        return .incomplete(reason: String(reason))
    }
}

package class OpenAIProvider: AIProvider {
    let host: any OpenAIProviderHost
    // Instance-level cache
    private let cachedApiKey: String?
    private let cachedBaseURL: URL?
    private let httpCredentialConsentEndpoint: String?
    private var failedSetup: Bool = false
    private let configuredMaxTokens: Int? // Add property to store configured max tokens
    private let overrideVersion: String? // Add property for API version override
    private let includeUsageInStream: Bool // Whether to include usage in streamed responses
    private let serviceTier: String? // Service tier for Responses API (auto/default/flex/priority)
    private let serviceLock = NSLock()
    private var cachedService: OpenAIService?

    package init(host: any OpenAIProviderHost, apiKey: String? = nil, baseURL: URL? = nil, configuredMaxTokens: Int? = nil, overrideVersion: String? = nil, includeUsageInStream: Bool = true, serviceTier: String? = nil, httpCredentialConsentEndpoint: String? = nil) {
        self.host = host
        cachedApiKey = apiKey
        cachedBaseURL = baseURL
        self.httpCredentialConsentEndpoint = httpCredentialConsentEndpoint
        self.configuredMaxTokens = configuredMaxTokens
        self.overrideVersion = overrideVersion
        self.includeUsageInStream = includeUsageInStream
        self.serviceTier = serviceTier
    }

    // MARK: - Provider-specific overrides

    /// Sub-classes can override to supply a model-specific token cap.
    /// Return `nil` to indicate "no special handling".
    open func providerSpecificMaxTokens(for model: AIModel) -> Int? {
        nil
    }

    /// Reuse the SDK's URLSession/connection pool, but never cache endpoint consent.
    open func getService() throws -> OpenAIService {
        let apiKey = cachedApiKey ?? ""
        if let baseURL = cachedBaseURL {
            try host.validateEndpoint(baseURL, apiKey: apiKey, consentEndpoint: httpCredentialConsentEndpoint)
        }

        return serviceLock.withLock {
            if let cachedService { return cachedService }
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 21600 // 6 hours
            configuration.timeoutIntervalForResource = 21600 // 6 hours

            let service: OpenAIService = if let baseURL = cachedBaseURL {
                OpenAIServiceFactory.service(
                    apiKey: apiKey,
                    overrideBaseURL: baseURL.absoluteString,
                    configuration: configuration,
                    overrideVersion: overrideVersion,
                    includeUsageInStream: includeUsageInStream,
                    debugEnabled: false
                )
            } else {
                OpenAIServiceFactory.service(
                    apiKey: apiKey,
                    configuration: configuration
                )
            }
            cachedService = service
            return service
        }
    }

    /// Returns a sensible default max token limit if caller has not provided one.
    private func defaultMaxTokens(for model: AIModel) -> Int {
        switch model {
        case .gpt41:
            16384
        case .o3:
            100_000
        case .o1Mini:
            65536
        case .o1Preview:
            32768
        case .gpt5Pro, .gpt5ProXHigh, .gpt54Pro, .gpt54ProXHigh:
            100_000
        // --- New o3/o3pro variants ---
        case .o3Low, .o3High:
            100_000 // same as o3
        case .gpt5, .gpt5Low, .gpt5High, .gpt5XHigh,
             .gpt54, .gpt54Low, .gpt54High, .gpt54XHigh,
             .gpt54Mini, .gpt54MiniLow, .gpt54MiniHigh, .gpt54MiniXHigh, .gpt54Nano,
             .gpt63Astra, .gpt63AstraLow, .gpt63AstraHigh, .gpt63AstraXHigh, .gpt63AstraMax,
             .gpt62Sol, .gpt62SolLow, .gpt62SolHigh, .gpt62SolXHigh, .gpt62SolMax,
             .gpt62Astra, .gpt62AstraLow, .gpt62AstraHigh, .gpt62AstraXHigh, .gpt62AstraMax,
             .gpt61Sol, .gpt61SolLow, .gpt61SolHigh, .gpt61SolXHigh, .gpt61SolMax,
             .gpt61Terra, .gpt61TerraNone, .gpt61TerraLow, .gpt61TerraHigh, .gpt61TerraXHigh, .gpt61TerraMax,
             .gpt6Astra, .gpt6AstraLow, .gpt6AstraHigh, .gpt6AstraXHigh, .gpt6AstraMax,
             .gpt6AstraPro, .gpt6AstraProLow, .gpt6AstraProHigh, .gpt6AstraProXHigh, .gpt6AstraProMax,
             .gpt6Luna, .gpt6LunaLow, .gpt6LunaHigh, .gpt6LunaXHigh, .gpt6Sol,
             .gpt5CodexLow, .gpt5CodexMed, .gpt5CodexHigh, .gpt5CodexXHigh:
            128_000
        // Fallback: Let the API handle it by not setting a token limit.
        default:
            2048
        }
    }

    private func resolvedMaxTokens(for model: AIModel, override maxTokens: Int?) -> Int {
        configuredMaxTokens
            ?? maxTokens
            ?? providerSpecificMaxTokens(for: model)
            ?? defaultMaxTokens(for: model)
    }

    func resolvedResponseMaxTokens(for model: AIModel, override maxTokens: Int?) -> Int? {
        let explicitOrProviderMax = configuredMaxTokens
            ?? maxTokens
            ?? providerSpecificMaxTokens(for: model)
        if case .openaiCustomResponses = model {
            return explicitOrProviderMax
        }
        if case .openaiCustomReasoning = model {
            return explicitOrProviderMax
        }
        return explicitOrProviderMax ?? defaultMaxTokens(for: model)
    }

    private func shouldOmitMaxOutputTokens(for model: AIModel) -> Bool {
        // Respect explicit user configuration
        if configuredMaxTokens != nil { return false }
        let baseModel = host.serviceTierBase(for: model)
        // Don't pass max_output_tokens for first-party OpenAI models — let the API handle defaults
        switch baseModel {
        case .gpt5Pro, .gpt5ProXHigh, .gpt54Pro, .gpt54ProXHigh,
             .o3, .o3Low, .o3High,
             .gpt5, .gpt5Low, .gpt5High, .gpt5XHigh,
             .gpt54, .gpt54Low, .gpt54High, .gpt54XHigh,
             .gpt54Mini, .gpt54MiniLow, .gpt54MiniHigh, .gpt54MiniXHigh, .gpt54Nano,
             .gpt63Astra, .gpt63AstraLow, .gpt63AstraHigh, .gpt63AstraXHigh, .gpt63AstraMax,
             .gpt62Sol, .gpt62SolLow, .gpt62SolHigh, .gpt62SolXHigh, .gpt62SolMax,
             .gpt62Astra, .gpt62AstraLow, .gpt62AstraHigh, .gpt62AstraXHigh, .gpt62AstraMax,
             .gpt61Sol, .gpt61SolLow, .gpt61SolHigh, .gpt61SolXHigh, .gpt61SolMax,
             .gpt61Terra, .gpt61TerraNone, .gpt61TerraLow, .gpt61TerraHigh, .gpt61TerraXHigh, .gpt61TerraMax,
             .gpt6Astra, .gpt6AstraLow, .gpt6AstraHigh, .gpt6AstraXHigh, .gpt6AstraMax,
             .gpt6AstraPro, .gpt6AstraProLow, .gpt6AstraProHigh, .gpt6AstraProXHigh, .gpt6AstraProMax,
             .gpt6Luna, .gpt6LunaLow, .gpt6LunaHigh, .gpt6LunaXHigh, .gpt6Sol,
             .gpt5CodexLow, .gpt5CodexMed, .gpt5CodexHigh, .gpt5CodexXHigh:
            return true
        default:
            return false
        }
    }

    // The createMessages method has been removed in favor of using RepoPromptDomainRuntime.AIMessage.openAIChatMessages

    // MARK: Helper – build the `input` array for the Responses API

    private func createResponseInput(for aiMessage: RepoPromptDomainRuntime.AIMessage) throws -> SwiftOpenAI.InputType {
        // Forward to the centralised builder defined on RepoPromptDomainRuntime.AIMessage
        try aiMessage.openAIResponsesInput()
    }

    // MARK: - Helper to decide whether to route via Responses-API

    private func shouldUseResponsesAPI(for model: AIModel) -> Bool {
        host.usesResponsesAPI(for: model)
    }

    /// OpenAI Responses `prompt_cache_key` improves prefix-cache shard affinity across follow-up
    /// turns and mode switches; only emit for OpenAI-hosted endpoints (never subclass endpoints
    /// such as Gemini/Grok/DeepSeek).
    private func resolvedPromptCacheKey(for aiMessage: RepoPromptDomainRuntime.AIMessage) -> String? {
        guard isOpenAIHostedEndpoint else { return nil }
        return aiMessage.promptCacheKey()
    }

    private var isOpenAIHostedEndpoint: Bool {
        guard let hostName = cachedBaseURL?.host?.lowercased() else { return true }
        return hostName == "api.openai.com" || hostName.hasSuffix(".openai.com")
    }

    func buildForegroundResponseParameters(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int?,
        stream: Bool
    ) throws -> ModelResponseParameter {
        let (baseModel, reasoningEffort) = resolveBaseModelAndEffort(for: model)

        var parameters = try ModelResponseParameter(
            input: createResponseInput(for: aiMessage),
            model: host.providerModel(for: baseModel)
        )

        if !aiMessage.systemPrompt.isEmpty {
            parameters.instructions = aiMessage.systemPrompt
        }

        if let cacheKey = resolvedPromptCacheKey(for: aiMessage) {
            parameters.promptCacheKey = cacheKey
        }

        if !shouldOmitMaxOutputTokens(for: model) {
            parameters.maxOutputTokens = maxTokens
        }

        if let effort = reasoningEffort {
            parameters.reasoning = stream
                ? Reasoning(effort: effort, summary: "auto")
                : Reasoning(effort: effort)
        }

        parameters.stream = stream
        parameters.serviceTier = resolvedServiceTier(for: model)
        parameters.tools = nil
        parameters.toolChoice = nil
        return parameters
    }

    /// The pinned SwiftOpenAI Reasoning value has no `mode` field. Keep its request
    /// encoding and transport, adding only the documented Responses execution mode.
    func buildProResponseRequest(_ parameters: ModelResponseParameter, model: AIModel) throws -> URLRequest {
        guard let mode = host.reasoningMode(for: model) else {
            throw AIProviderError.invalidResponse(detail: "A Pro response request requires a Pro model selection.")
        }
        let apiKey = cachedApiKey ?? ""
        let baseURL = cachedBaseURL ?? URL(string: "https://api.openai.com")!
        try host.validateEndpoint(baseURL, apiKey: apiKey, consentEndpoint: httpCredentialConsentEndpoint)
        let url = baseURL.appendingPathComponent(overrideVersion ?? "v1").appendingPathComponent("responses")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(OpenAIResponseModeParameters(parameters: parameters, mode: mode))
        return request
    }

    private func createResponse(
        _ parameters: ModelResponseParameter,
        model: AIModel,
        service: OpenAIService
    ) async throws -> ResponseModel {
        guard host.reasoningMode(for: model) != nil else {
            return try await service.responseCreate(parameters)
        }
        let request = try buildProResponseRequest(parameters, model: model)
        return try await service.fetch(debugEnabled: false, type: ResponseModel.self, with: request)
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

    package func streamMessage(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int?
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let finalMaxTokens = resolvedMaxTokens(for: model, override: maxTokens)

        // Honour user / model override that disables streaming entirely
        let forceCompletion = !host.canStream(for: model)

        // Route via Responses-API when required
        if shouldUseResponsesAPI(for: model) {
            let responseMaxTokens = resolvedResponseMaxTokens(for: model, override: maxTokens)
            // Pro can reason silently for longer than a foreground connection or the
            // Context Builder inactivity budget. Use the existing background job path
            // and renew liveness from actual status responses while it is processing.
            if forceCompletion || host.reasoningMode(for: model) == "pro" {
                let response = try await createBackgroundResponse(
                    aiMessage,
                    model: model,
                    maxTokens: responseMaxTokens
                )
                return try await streamResponse(id: response.id)
            } else {
                // Real streaming via SSE (responseCreateStream)
                return try await getResponseStreamViaResponsesAPI(
                    aiMessage,
                    model: model,
                    maxTokens: responseMaxTokens
                )
            }
        }

        // Handle other non-streaming models via completeMessage
        if !host.canStream(for: model) {
            let result = try await completeMessage(aiMessage, model: model, maxTokens: finalMaxTokens)
            return AsyncThrowingStream { continuation in
                continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: result.text, reasoning: nil, promptTokens: nil, completionTokens: result.completionTokens))
                switch result.completionOutcome {
                case .completed:
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens))
                case let .incomplete(reason):
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, stopReason: reason))
                }
                continuation.finish()
            }
        }

        // Existing streaming logic follows...
        // NEW o3 flags
        let modelIsO3High = (model == .o3High)
        let modelIsO3Low = (model == .o3Low)

        // Decide base model
        let effectiveModel: AIModel = if modelIsO3High || modelIsO3Low {
            .o3
        } else {
            model
        }

        print("Effective model: \(effectiveModel)")

        let isO1PreviewOrMini = (effectiveModel == .o1Mini || effectiveModel == .o1Preview)
        let messages = try aiMessage.openAIChatMessages(embedSystemPrompt: isO1PreviewOrMini)
        var parameters = ChatCompletionParameters(
            messages: messages,
            model: host.providerModel(for: effectiveModel)
        )

        if finalMaxTokens != 2048 {
            switch effectiveModel {
            case .o3, .o1Mini, .o1Preview:
                parameters.maCompletionTokens = finalMaxTokens
            default:
                parameters.maxTokens = finalMaxTokens
            }
        }

        if modelIsO3High {
            parameters.reasoningEffort = "high"
        } else if modelIsO3Low {
            parameters.reasoningEffort = "low"
        }

        // Apply temperature from RepoPromptDomainRuntime.AIMessage if provided for models that support it
        if let messageTemperature = host.effectiveTemperature(for: aiMessage, model: effectiveModel),
           ![.o3, .o1Mini, .o1Preview].contains(effectiveModel)
        {
            parameters.temperature = messageTemperature
        }

        let service = try getService()
        let request = try buildChatStreamRequest(parameters)
        return try await chatCompletionStream(service: service, request: request)
    }

    /// The streaming chat request SwiftOpenAI would build for the service `getService()`
    /// configures. The no-base-URL branch uses the factory defaults (`v1`, usage included).
    func buildChatStreamRequest(_ parameters: ChatCompletionParameters) throws -> URLRequest {
        let usesCustomBaseURL = cachedBaseURL != nil
        return try OpenAIChatStreamRequest.make(
            parameters: parameters,
            apiKey: cachedApiKey ?? "",
            baseURL: cachedBaseURL?.absoluteString ?? "https://api.openai.com",
            version: (usesCustomBaseURL ? overrideVersion : nil) ?? "v1",
            includeUsage: usesCustomBaseURL ? includeUsageInStream : true
        )
    }

    /// Sends `request` on the service's shared session and bridges the SSE body.
    ///
    /// Same transport and HTTP-status handling as SwiftOpenAI `fetchStream`, but parsed
    /// here so in-band errors (`event: error`, `{"error": …}`) fail the stream with the
    /// upstream message, and so an end-of-file without a finish reason reports
    /// count-only `ProviderStreamEndDiagnostics`.
    private func chatCompletionStream(
        service: OpenAIService,
        request: URLRequest
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let startedAt = ContinuousClock.now
        let session = service.session
        let decoder = service.decoder
        let (bytes, response) = try await session.bytes(for: request, delegate: session.delegate as? URLSessionTaskDelegate)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.requestFailed(description: "invalid response unable to get a valid HTTPURLResponse")
        }
        guard httpResponse.statusCode == 200 else {
            var errorMessage = "status code \(httpResponse.statusCode)"
            do {
                let data = try await bytes.reduce(into: Data()) { $0.append($1) }
                let error = try decoder.decode(OpenAIErrorResponse.self, from: data)
                errorMessage += " \(error.error.message ?? "NO ERROR MESSAGE PROVIDED")"
            } catch {
                errorMessage = "status code \(httpResponse.statusCode)"
            }
            throw APIError.responseUnsuccessful(description: errorMessage, statusCode: httpResponse.statusCode)
        }

        return AsyncThrowingStream { continuation in
            let bridgeTask = Task {
                do {
                    var promptTokens: Int? = nil
                    var completionTokens: Int? = nil
                    var cacheReadTokens: Int? = nil
                    var observedCompletionOutcome: RepoPromptDomainRuntime.AIProviderCompletionOutcome?
                    var diagnostics = ProviderStreamEndDiagnosticsRecorder(startedAt: startedAt)
                    var events = ProviderSSEEventState()
                    let byteCounter = ProviderStreamByteCounter()
                    var sawDoneMarker = false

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
                            sawDoneMarker = true
                            break
                        }
                        diagnostics.noteDataEvent()
                        if let streamError = ProviderInBandStreamError.parse(payload: payload, isErrorEvent: isErrorEvent) {
                            throw AIProviderError.invalidResponse(detail: "The provider reported a stream error: \(streamError.detail)")
                        }

                        let result = try Self.decodeChatChunk(payload, decoder: decoder)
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
                            promptTokens = usage.promptTokens
                            completionTokens = usage.completionTokens
                            if let cached = usage.promptTokensDetails?.cachedTokens {
                                cacheReadTokens = cached
                            }
                        }

                        if !content.isEmpty || !reasoning.isEmpty {
                            diagnostics.noteContent()
                            continuation.yield(
                                RepoPromptDomainRuntime.AIStreamResult(type: "content", text: content, reasoning: reasoning, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens)
                            )
                        }
                        if let completionOutcome = openAIChatCompletionOutcome(finishReason) {
                            diagnostics.noteFinishReason()
                            observedCompletionOutcome = completionOutcome
                        }
                    }
                    if sawDoneMarker {
                        bytes.task.cancel()
                    }
                    switch observedCompletionOutcome {
                    case .completed:
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens))
                    case let .incomplete(reason):
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, stopReason: reason))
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
    private static func decodeChatChunk(_ payload: Substring, decoder: JSONDecoder) throws -> ChatCompletionChunkObject {
        do {
            return try decoder.decode(ChatCompletionChunkObject.self, from: Data(payload.utf8))
        } catch let DecodingError.keyNotFound(key, context) {
            throw APIError.dataCouldNotBeReadMissingData(
                description: "Key '\(key.stringValue)' not found: \(context.debugDescription)codingPath: \(context.codingPath)"
            )
        }
    }

    /// Method to handle o1pro using the Responses API
    private func getResponseViaResponsesAPI(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel, // Keep model parameter for clarity and potential future use
        maxTokens: Int? // Keep maxTokens parameter
    ) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let service = try getService()
        let parameters = try buildForegroundResponseParameters(
            aiMessage,
            model: model,
            maxTokens: maxTokens,
            stream: false
        )

        do {
            // Assuming responseCreate exists in the service layer as per previous code.
            let response = try await createResponse(parameters, model: model, service: service)

            let completionOutcome: RepoPromptDomainRuntime.AIProviderCompletionOutcome
            if response.status == .completed {
                completionOutcome = .completed
            } else if response.status == .incomplete {
                completionOutcome = .incomplete(reason: response.incompleteDetails?.reason ?? "unknown")
            } else {
                let statusString = response.status?.rawValue ?? "unknown"
                let errorDetail = response.error?.message ?? "Response status was '\(statusString)'"
                throw AIProviderError.invalidResponse(detail: "Responses API call failed. Status: \(statusString). Detail: \(errorDetail)")
            }

            // Extract text content using the convenience property
            guard let responseText = response.outputText, !responseText.isEmpty else {
                // Handle cases where the response completed but has no text output
                throw AIProviderError.invalidResponse(detail: "Responses API call completed but returned no text content.")
            }

            var promptTokens: Int? = nil
            var completionTokens: Int? = nil
            var cacheReadTokens: Int? = nil

            if let usage = response.usage {
                promptTokens = usage.inputTokens
                completionTokens = usage.outputTokens
                cacheReadTokens = usage.inputTokensDetails?.cachedTokens
            }

            return RepoPromptDomainRuntime.AICompletionResult(
                text: responseText,
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                cacheReadTokens: cacheReadTokens,
                completionOutcome: completionOutcome
            )

        } catch let error as APIError {
            // Handle specific API errors from the SwiftOpenAI library
            throw AIProviderError.apiError(source: error) // Wrap the original APIError

        } catch let error as AIProviderError {
            // Re-throw known provider errors
            throw error
        } catch {
            // Handle other unexpected errors during the API call
            throw AIProviderError.unknown(source: error) // Wrap unknown errors
        }
    }

    // MARK: – Streaming helper for the Responses API

    /// Creates an *async* stream backed by the `responseCreateStream` SSE
    /// endpoint and converts `ResponseStreamEvent`s into `RepoPromptDomainRuntime.AIStreamResult`s.
    private func getResponseStreamViaResponsesAPI(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int?
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let service = try getService()
        let parameters = try buildForegroundResponseParameters(
            aiMessage,
            model: model,
            maxTokens: maxTokens,
            stream: true
        )

        let sseStream: AsyncThrowingStream<ResponseStreamEvent, Error>
        if host.reasoningMode(for: model) != nil {
            let request = try buildProResponseRequest(parameters, model: model)
            sseStream = try await service.fetchStream(debugEnabled: false, type: ResponseStreamEvent.self, with: request)
        } else {
            sseStream = try await service.responseCreateStream(parameters)
        }
        return bridgeResponseStream(sseStream)
    }

    package func completeMessage(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int? = nil
    ) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let finalMaxTokens = resolvedMaxTokens(for: model, override: maxTokens)

        if shouldUseResponsesAPI(for: model) {
            return try await getResponseViaResponsesAPI(
                aiMessage,
                model: model,
                maxTokens: resolvedResponseMaxTokens(for: model, override: maxTokens)
            )
        }

        let isO1PreviewOrMini = (model == .o1Mini || model == .o1Preview)
        let messages = try aiMessage.openAIChatMessages(embedSystemPrompt: isO1PreviewOrMini)
        var parameters = ChatCompletionParameters(
            messages: messages,
            model: host.providerModel(for: model)
        )

        // NEW o3 flags
        let modelIsO3High = (model == .o3High)
        let modelIsO3Low = (model == .o3Low)

        // Decide base model
        let effectiveModel: AIModel = if modelIsO3High || modelIsO3Low {
            .o3
        } else {
            model
        }

        if finalMaxTokens != 2048 {
            switch effectiveModel {
            case .o3, .o1Mini, .o1Preview:
                parameters.maCompletionTokens = finalMaxTokens
            default:
                parameters.maxTokens = finalMaxTokens
            }
        }

        if modelIsO3High {
            parameters.reasoningEffort = "high"
        } else if modelIsO3Low {
            parameters.reasoningEffort = "low"
        }

        // Apply user-defined temperature if override is enabled for models that support it
        if let messageTemperature = host.effectiveTemperature(for: aiMessage, model: effectiveModel),
           ![.o3, .o1Mini, .o1Preview].contains(effectiveModel)
        {
            parameters.temperature = messageTemperature
        }

        let service = try getService()
        let response = try await service.startChat(parameters: parameters)

        // Extract token usage if available
        let promptTokens = response.usage?.promptTokens
        let completionTokens = response.usage?.completionTokens
        let cacheReadTokens = response.usage?.promptTokensDetails?.cachedTokens

        let choice = response.choices?.first
        let content = choice?.message?.content ?? ""
        let completionOutcome = openAIChatCompletionOutcome(choice?.finishReason)
            ?? .incomplete(reason: "missing_finish_reason")

        // Return an RepoPromptDomainRuntime.AICompletionResult with content and token counts
        return RepoPromptDomainRuntime.AICompletionResult(
            text: content,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cacheReadTokens: cacheReadTokens,
            completionOutcome: completionOutcome
        )
    }

    /// Example testKey usage
    package func testAPIKey(model: AIModel = .gpt54Mini) async throws -> Bool {
        let testMessage = RepoPromptDomainRuntime.AIMessage(systemPrompt: "You are a helpful assistant.", userMessage: "Say hello")
        // Don't set max tokens for test - let the API use defaults to avoid minimum token errors

        // Try the requested model first
        do {
            let response = try await callAppropriateCompletion(for: model, message: testMessage, nil)
            if response.lowercased().contains("hello") { return true }
        } catch {
            print("Initial model \(host.displayName(for: model)) failed in testAPIKey: \(error)")
        }

        // Fallback chain: gpt41 -> gpt5Low
        let fallbacks: [AIModel] = [.gpt41, .gpt5Low].filter { $0 != model }
        for fallback in fallbacks {
            do {
                print("Falling back to \(host.displayName(for: fallback)) in testAPIKey...")
                let response = try await callAppropriateCompletion(for: fallback, message: testMessage, nil)
                if response.lowercased().contains("hello") { return true }
            } catch {
                print("Fallback model \(host.displayName(for: fallback)) failed in testAPIKey: \(error)")
            }
        }

        // All attempts failed
        print("All models failed in testAPIKey.")
        return false
    }

    func bridgeResponseStream(_ stream: AsyncThrowingStream<ResponseStreamEvent, Error>) -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var promptTokens: Int?
                    var completionTokens: Int?
                    var cacheReadTokens: Int?
                    var observedCompletionOutcome: RepoPromptDomainRuntime.AIProviderCompletionOutcome?
                    var activityThrottle = ProviderTransportActivityThrottle()

                    for try await event in stream {
                        if Task.isCancelled { break }
                        switch event {
                        case let .outputTextDelta(delta):
                            if !delta.delta.isEmpty {
                                continuation.yield(
                                    RepoPromptDomainRuntime.AIStreamResult(
                                        type: "content",
                                        text: delta.delta,
                                        reasoning: nil,
                                        promptTokens: nil,
                                        completionTokens: nil,
                                        cost: nil
                                    )
                                )
                            }
                        case let .reasoningSummaryTextDelta(delta):
                            if !delta.delta.isEmpty {
                                continuation.yield(
                                    RepoPromptDomainRuntime.AIStreamResult(
                                        type: "content",
                                        text: nil,
                                        reasoning: delta.delta,
                                        promptTokens: nil,
                                        completionTokens: nil,
                                        cost: nil
                                    )
                                )
                            }
                        case let .responseCompleted(completed):
                            observedCompletionOutcome = .completed
                            if let usage = completed.response.usage {
                                promptTokens = usage.inputTokens
                                completionTokens = usage.outputTokens
                                cacheReadTokens = usage.inputTokensDetails?.cachedTokens
                            }
                        case let .responseFailed(failed):
                            let message = failed.response.error?.message ?? "Responses API returned a failure."
                            throw AIProviderError.invalidResponse(detail: message)
                        case let .responseIncomplete(incomplete):
                            let reason = incomplete.response.incompleteDetails?.reason ?? "unknown"
                            observedCompletionOutcome = .incomplete(reason: reason)
                        case let .error(errorEvent):
                            throw APIError.requestFailed(description: errorEvent.prettyDescription)
                        default:
                            // Keepalive and structural events are received transport
                            // activity even when no answer or reasoning text is ready.
                            if activityThrottle.shouldEmit(at: .now) {
                                continuation.yield(ProviderTransportActivity.result())
                            }
                        }
                    }

                    switch observedCompletionOutcome {
                    case .completed:
                        continuation.yield(
                            RepoPromptDomainRuntime.AIStreamResult(
                                type: "message_stop",
                                text: nil,
                                reasoning: nil,
                                promptTokens: promptTokens,
                                completionTokens: completionTokens,
                                cacheReadTokens: cacheReadTokens,
                                cost: nil
                            )
                        )
                    case let .incomplete(reason):
                        continuation.yield(
                            RepoPromptDomainRuntime.AIStreamResult(
                                type: RepoPromptDomainRuntime.AIStreamResult.incompleteType,
                                text: nil,
                                promptTokens: promptTokens,
                                completionTokens: completionTokens,
                                cacheReadTokens: cacheReadTokens,
                                stopReason: reason
                            )
                        )
                    case nil:
                        break
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func buildBackgroundResponseParameters(
        _ aiMessage: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int?
    ) throws -> ModelResponseParameter {
        let (baseModel, reasoningEffort) = resolveBaseModelAndEffort(for: model)
        var parameters = try ModelResponseParameter(
            input: aiMessage.openAIResponsesInput(),
            model: host.providerModel(for: baseModel)
        )

        if !aiMessage.systemPrompt.isEmpty {
            parameters.instructions = aiMessage.systemPrompt
        }

        if let cacheKey = resolvedPromptCacheKey(for: aiMessage) {
            parameters.promptCacheKey = cacheKey
        }

        // Don't pass max_output_tokens for Pro models — the API rejects it.
        if !shouldOmitMaxOutputTokens(for: model) {
            parameters.maxOutputTokens = maxTokens
        }

        if let effort = reasoningEffort {
            parameters.reasoning = Reasoning(effort: effort)
        }

        // Only apply temperature for non-reasoning models (reasoning models don't support it)
        if reasoningEffort == nil, let temperature = host.effectiveTemperature(for: aiMessage, model: baseModel) {
            parameters.temperature = temperature
        }

        // Apply service tier if configured (per-model override takes precedence)
        parameters.serviceTier = resolvedServiceTier(for: model)

        parameters.background = true
        parameters.stream = false
        return parameters
    }

    /// Helper function to decide whether to use completeMessage or getResponseViaResponsesAPI
    private func callAppropriateCompletion(for model: AIModel, message: RepoPromptDomainRuntime.AIMessage, _ maxTokens: Int?) async throws -> String {
        if shouldUseResponsesAPI(for: model) {
            // Pass the RepoPromptDomainRuntime.AIMessage and maxTokens directly
            let result = try await getResponseViaResponsesAPI(message, model: model, maxTokens: maxTokens)
            return result.text
        } else {
            // Assuming other non-streaming models should use completeMessage
            // Note: This assumes completeMessage doesn't internally try to stream.
            // If completeMessage *can* handle streaming models, this logic might need adjustment.
            // For now, assume completeMessage is for non-streaming, non-o1pro models.
            let result = try await completeMessage(message, model: model, maxTokens: maxTokens)
            return result.text
        }
    }

    package func dispose() async {
        // No resources to free in this example
    }

    // MARK: - Service Tier Resolution

    /// Returns the effective service tier for a request - prefers per-model override over global setting
    private func resolvedServiceTier(for model: AIModel) -> String? {
        switch host.serviceTierBase(for: model) {
        case .openaiCustomResponses, .openaiCustomReasoning:
            return nil
        default:
            break
        }
        return host.serviceTierOverride(for: model) ?? serviceTier
    }

    // MARK: - Variant Mapping Helper

    /// Returns the canonical base model and its associated reasoning effort
    /// string ("high", "medium", "low" or `nil` when not applicable).
    private func resolveBaseModelAndEffort(for model: AIModel)
        -> (baseModel: AIModel, reasoningEffort: String?)
    {
        // Unwrap tier variants first
        let model = host.serviceTierBase(for: model)
        switch model {
        case .gpt5Pro: return (.gpt5Pro, "high")
        case .gpt5ProXHigh: return (.gpt5Pro, "xhigh")
        case .gpt54Pro: return (.gpt54Pro, "high")
        case .gpt54ProXHigh: return (.gpt54Pro, "xhigh")
        case .o3High: return (.o3, "high")
        case .o3Low: return (.o3, "low")
        case .o3: return (.o3, "medium")
        case .gpt5XHigh: return (.gpt5, "xhigh")
        case .gpt5High: return (.gpt5, "high")
        case .gpt5Low: return (.gpt5, "low")
        case .gpt5: return (.gpt5, "medium")
        case .gpt54XHigh: return (.gpt54, "xhigh")
        case .gpt54High: return (.gpt54, "high")
        case .gpt54Low: return (.gpt54, "low")
        case .gpt54: return (.gpt54, "medium")
        // ── GPT-6 family (no none/minimal on 6.1 Sol or Astra) ──
        case .gpt63Astra, .gpt63AstraLow, .gpt63AstraHigh, .gpt63AstraXHigh, .gpt63AstraMax:
            return (.gpt63Astra, host.defaultReasoningEffort(for: model))
        case .gpt62Sol, .gpt62SolLow, .gpt62SolHigh, .gpt62SolXHigh, .gpt62SolMax:
            return (.gpt62Sol, host.defaultReasoningEffort(for: model))
        case .gpt62Astra, .gpt62AstraLow, .gpt62AstraHigh, .gpt62AstraXHigh, .gpt62AstraMax:
            return (.gpt62Astra, host.defaultReasoningEffort(for: model))
        case .gpt61Terra, .gpt61TerraNone, .gpt61TerraLow, .gpt61TerraHigh, .gpt61TerraXHigh, .gpt61TerraMax:
            return (.gpt61Terra, host.defaultReasoningEffort(for: model))
        case .gpt61SolMax: return (.gpt61Sol, "max")
        case .gpt61SolXHigh: return (.gpt61Sol, "xhigh")
        case .gpt61SolHigh: return (.gpt61Sol, "high")
        case .gpt61SolLow: return (.gpt61Sol, "low")
        case .gpt61Sol: return (.gpt61Sol, "medium")
        case .gpt6AstraPro: return (.gpt6Astra, "medium")
        case .gpt6AstraProLow: return (.gpt6Astra, "low")
        case .gpt6AstraProHigh: return (.gpt6Astra, "high")
        case .gpt6AstraProXHigh: return (.gpt6Astra, "xhigh")
        case .gpt6AstraProMax: return (.gpt6Astra, "max")
        case .gpt6AstraMax: return (.gpt6Astra, "max")
        case .gpt6AstraXHigh: return (.gpt6Astra, "xhigh")
        case .gpt6AstraHigh: return (.gpt6Astra, "high")
        case .gpt6AstraLow: return (.gpt6Astra, "low")
        case .gpt6Astra: return (.gpt6Astra, "medium")
        case .gpt6LunaXHigh: return (.gpt6Luna, "xhigh")
        case .gpt6LunaHigh: return (.gpt6Luna, "high")
        case .gpt6LunaLow: return (.gpt6Luna, "low")
        case .gpt6Luna: return (.gpt6Luna, "medium")
        case .gpt6Sol: return (.gpt6Sol, "medium")
        // ── gpt5-codex-max family (Responses API) ──
        case .gpt5CodexXHigh: return (.gpt5CodexMed, "xhigh")
        case .gpt5CodexHigh: return (.gpt5CodexMed, "high")
        case .gpt5CodexMed: return (.gpt5CodexMed, "medium")
        case .gpt5CodexLow: return (.gpt5CodexMed, "low")
        // ── gpt-5.4-mini family ──
        case .gpt54MiniXHigh: return (.gpt54Mini, "xhigh")
        case .gpt54MiniHigh: return (.gpt54Mini, "high")
        case .gpt54MiniLow: return (.gpt54Mini, "low")
        case .gpt54Mini: return (.gpt54Mini, "medium")
        case .openaiCustomReasoning:
            return (model, host.defaultReasoningEffort(for: model))
        default: return (model, nil)
        }
    }
}

extension OpenAIProvider: ResponsesJobProvider {
    package func createBackgroundResponse(
        _ message: RepoPromptDomainRuntime.AIMessage,
        model: AIModel,
        maxTokens: Int?
    ) async throws -> ResponseModel {
        let parameters = try buildBackgroundResponseParameters(message, model: model, maxTokens: maxTokens)
        let response = try await createResponse(parameters, model: model, service: getService())

        if response.status == .failed {
            let detail = response.error?.message ?? response.incompleteDetails?.reason ?? "Responses API returned a failed status."
            throw AIProviderError.invalidResponse(detail: detail)
        }
        return response
    }

    package func fetchResponse(id: String) async throws -> ResponseModel {
        try await getService().responseModel(id: id, parameters: nil)
    }

    package func streamResponse(id: String) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let service = try getService()

        // Use polling instead of SSE for more reliable background job monitoring
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var lastStatus: ResponseModel.Status?
                    var pollCount = 0

                    /// Exponential backoff: 2s, 3s, 4s, 5s... capped at 10s
                    func pollInterval() -> Duration {
                        .seconds(min(2 + pollCount, 10))
                    }

                    continuation.yield(
                        RepoPromptDomainRuntime.AIStreamResult(
                            type: "content",
                            text: nil,
                            reasoning: "Background job started, polling for updates...\n",
                            promptTokens: nil,
                            completionTokens: nil,
                            cost: nil
                        )
                    )

                    while !Task.isCancelled {
                        let response = try await service.responseModel(id: id, parameters: nil)
                        try Task.checkCancellation()
                        pollCount += 1

                        // An unchanged queued/in-progress status still proves the
                        // server is reachable. A blocked or failed poll emits nothing.
                        if response.status == .queued || response.status == .inProgress {
                            continuation.yield(ProviderTransportActivity.result())
                        }

                        // Emit status change updates
                        if response.status != lastStatus {
                            lastStatus = response.status
                            let statusMessage = switch response.status {
                            case .queued:
                                "Job queued, waiting for processing...\n"
                            case .inProgress:
                                "Processing started...\n"
                            case .completed, .failed, .incomplete, .cancelled, .none:
                                "" // Will be handled below
                            }
                            if !statusMessage.isEmpty {
                                continuation.yield(
                                    RepoPromptDomainRuntime.AIStreamResult(
                                        type: "content",
                                        text: nil,
                                        reasoning: statusMessage,
                                        promptTokens: nil,
                                        completionTokens: nil,
                                        cost: nil
                                    )
                                )
                            }
                        }

                        // Check for terminal states
                        switch response.status {
                        case .completed, .incomplete:
                            // Extract any available output before reporting the terminal outcome
                            var outputText = ""
                            var reasoningText = ""
                            for item in response.output {
                                switch item {
                                case let .message(msg):
                                    for content in msg.content {
                                        if case let .outputText(textContent) = content {
                                            outputText += textContent.text
                                        }
                                    }
                                case let .reasoning(reasoning):
                                    for summary in reasoning.summary {
                                        reasoningText += summary.text
                                    }
                                default:
                                    break
                                }
                            }

                            if !reasoningText.isEmpty {
                                continuation.yield(
                                    RepoPromptDomainRuntime.AIStreamResult(
                                        type: "content",
                                        text: nil,
                                        reasoning: reasoningText,
                                        promptTokens: nil,
                                        completionTokens: nil,
                                        cost: nil
                                    )
                                )
                            }

                            if !outputText.isEmpty {
                                continuation.yield(
                                    RepoPromptDomainRuntime.AIStreamResult(
                                        type: "content",
                                        text: outputText,
                                        reasoning: nil,
                                        promptTokens: nil,
                                        completionTokens: nil,
                                        cost: nil
                                    )
                                )
                            }

                            let didComplete = response.status == .completed
                            continuation.yield(
                                RepoPromptDomainRuntime.AIStreamResult(
                                    type: didComplete ? "message_stop" : RepoPromptDomainRuntime.AIStreamResult.incompleteType,
                                    text: nil,
                                    reasoning: nil,
                                    promptTokens: response.usage?.inputTokens,
                                    completionTokens: response.usage?.outputTokens,
                                    cacheReadTokens: response.usage?.inputTokensDetails?.cachedTokens,
                                    cost: nil,
                                    stopReason: didComplete ? nil : response.incompleteDetails?.reason ?? "unknown"
                                )
                            )
                            continuation.finish()
                            return

                        case .failed:
                            let message = response.error?.message ?? "Background job failed."
                            throw AIProviderError.invalidResponse(detail: message)

                        case .cancelled:
                            throw AIProviderError.invalidResponse(detail: "Background job was cancelled.")

                        case .queued, .inProgress, .none:
                            // Continue polling with exponential backoff
                            try await Task.sleep(for: pollInterval())
                        }
                    }

                    // If we exit the loop due to cancellation
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { termination in
                task.cancel()
                // Cancel the background job on the server to prevent wasted tokens
                if case .cancelled = termination {
                    Task {
                        _ = try? await service.responseCancel(id: id)
                    }
                }
            }
        }
    }

    package func cancelResponse(id: String) async throws -> ResponseModel {
        try await getService().responseCancel(id: id)
    }
}
