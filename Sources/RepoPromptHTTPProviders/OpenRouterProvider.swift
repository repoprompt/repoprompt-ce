import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import SwiftOpenAI

package class OpenRouterProvider: AIProvider {
    private static let endpointURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private static let maxExplicitCacheBreakpoints = 4

    private struct CachedTransport {
        let headers: [String: String]
        let service: OpenAIService
        let session: URLSession
    }

    private let cachedApiKey: String
    private let host: any OpenRouterHTTPHost
    private let sessionConfigurationFactory: (() -> URLSessionConfiguration)?
    private let serviceLock = NSLock()
    private var cachedTransport: CachedTransport?

    package init(apiKey: String, host: any OpenRouterHTTPHost, sessionConfigurationFactory: (() -> URLSessionConfiguration)? = nil) {
        cachedApiKey = apiKey
        self.host = host
        self.sessionConfigurationFactory = sessionConfigurationFactory
    }

    /// OpenRouter forwards explicit `cache_control: { "type": "ephemeral" }` multipart blocks
    /// to Anthropic Claude and Google Gemini backends; other routed backends (OpenAI, DeepSeek,
    /// etc.) rely on automatic prefix caching and may reject unknown `cache_control` fields.
    package static func supportsExplicitCacheControl(modelName: String) -> Bool {
        let normalized = modelName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("anthropic/") || normalized.hasPrefix("google/")
    }

    private func getConfiguration() -> OpenRouterConfiguration {
        host.configuration()
    }

    private func getTransport() -> CachedTransport {
        let config = getConfiguration()

        // Merge default headers with custom headers
        var headers = [
            "HTTP-Referer": "https://repoprompt.com/",
            "X-Title": "Repo Prompt"
        ]

        // Add custom headers from configuration only if useCustomSettings is true
        if config.useCustomSettings {
            for (key, value) in config.customHeaders {
                headers[key] = value
            }
        }

        // Headers are request-time policy. Reuse the connection pool only while they match;
        // changing custom headers must not keep sending stale credentials or routing policy.
        return serviceLock.withLock {
            if let cachedTransport, cachedTransport.headers == headers { return cachedTransport }
            let configuration = sessionConfigurationFactory?() ?? URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 21600 // 6 hours
            configuration.timeoutIntervalForResource = 21600 // 6 hours

            let service = OpenAIServiceFactory.service(
                apiKey: cachedApiKey,
                overrideBaseURL: "https://openrouter.ai",
                configuration: configuration,
                proxyPath: "api",
                extraHeaders: headers,
                debugEnabled: false
            )
            let session = URLSession(configuration: configuration)
            let transport = CachedTransport(headers: headers, service: service, session: session)
            cachedTransport = transport
            return transport
        }
    }

    package func streamMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: AIModel, maxTokens: Int?) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        // If model streaming is disabled, use completeMessage instead
        if !host.canStream(for: model) {
            let result = try await completeMessage(aiMessage, model: model, maxTokens: maxTokens)
            return AsyncThrowingStream { continuation in
                continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: result.text, reasoning: nil, promptTokens: nil, completionTokens: nil))
                switch result.completionOutcome {
                case .completed:
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, cost: result.cost))
                case let .incomplete(reason):
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, cost: result.cost, stopReason: reason))
                }
                continuation.finish()
            }
        }

        let resolvedModelName = host.modelName(for: model)
        let config = getConfiguration()
        let effectiveMaxTokens = config.useCustomSettings ? (maxTokens ?? config.baseConfig.maxTokens) : 8192
        let effectiveTemperature = host.effectiveTemperature(for: aiMessage, model: model)

        if Self.supportsExplicitCacheControl(modelName: resolvedModelName),
           Self.hasCacheableContent(in: aiMessage)
        {
            return try await streamWithExplicitCacheControl(
                aiMessage: aiMessage,
                modelName: resolvedModelName,
                maxTokens: effectiveMaxTokens,
                temperature: effectiveTemperature
            )
        }

        let messages = try aiMessage.openAIChatMessages(embedSystemPrompt: false)
        let parameters = ChatCompletionParameters(
            messages: messages,
            model: .custom(resolvedModelName),
            maxTokens: effectiveMaxTokens,
            temperature: effectiveTemperature
        )

        let transport = getTransport()
        let stream = try await transport.service.startStreamedChat(parameters: parameters)

        print("Model: \(resolvedModelName)")

        return AsyncThrowingStream { continuation in
            Task {
                do {
                    var promptTokens: Int? = nil
                    var completionTokens: Int? = nil
                    var cacheReadTokens: Int? = nil
                    var cost: Double? = nil
                    var observedCompletionOutcome: AIProviderCompletionOutcome?

                    for try await chunk in stream {
                        let choice = chunk.choices?.first
                        let content = choice?.delta?.content
                        let reasoning = choice?.delta?.reasoningContent
                        let finishReason = choice?.finishReason

                        if let usage = chunk.usage {
                            promptTokens = usage.promptTokens
                            completionTokens = usage.completionTokens
                            if let cached = usage.promptTokensDetails?.cachedTokens {
                                cacheReadTokens = cached
                            }
                            cost = usage.cost
                        }

                        if let c = content, !c.isEmpty {
                            continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: c, reasoning: reasoning, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cost: cost))
                        } else if let r = reasoning, !r.isEmpty {
                            continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: nil, reasoning: r))
                        }
                        if let completionOutcome = openAIChatCompletionOutcome(finishReason) {
                            observedCompletionOutcome = completionOutcome
                        }
                    }

                    switch observedCompletionOutcome {
                    case .completed:
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cost: cost))
                    case let .incomplete(reason):
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cost: cost, stopReason: reason))
                    case nil:
                        break
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    package func completeMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: AIModel, maxTokens: Int?) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let resolvedModelName = host.modelName(for: model)
        let config = getConfiguration()
        let effectiveMaxTokens = config.useCustomSettings ? (maxTokens ?? config.baseConfig.maxTokens) : maxTokens
        let effectiveTemperature = host.effectiveTemperature(for: aiMessage, model: model)

        if Self.supportsExplicitCacheControl(modelName: resolvedModelName),
           Self.hasCacheableContent(in: aiMessage)
        {
            return try await completeWithExplicitCacheControl(
                aiMessage: aiMessage,
                modelName: resolvedModelName,
                maxTokens: effectiveMaxTokens,
                temperature: effectiveTemperature
            )
        }

        let messages = try aiMessage.openAIChatMessages(embedSystemPrompt: false)
        let parameters = ChatCompletionParameters(
            messages: messages,
            model: .custom(resolvedModelName),
            maxTokens: effectiveMaxTokens,
            temperature: effectiveTemperature
        )

        let transport = getTransport()
        let completion = try await transport.service.startChat(parameters: parameters)

        let promptTokens = completion.usage?.promptTokens
        let completionTokens = completion.usage?.completionTokens
        let cacheReadTokens = completion.usage?.promptTokensDetails?.cachedTokens
        let cost = completion.usage?.cost

        let choice = completion.choices?.first
        let content = choice?.message?.content ?? ""
        let completionOutcome = openAIChatCompletionOutcome(choice?.finishReason)
            ?? .incomplete(reason: "missing_finish_reason")

        return RepoPromptDomainRuntime.AICompletionResult(
            text: content,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cacheReadTokens: cacheReadTokens,
            cost: cost,
            completionOutcome: completionOutcome
        )
    }

    // MARK: - Explicit Cache Control Path (Anthropic & Gemini via OpenRouter)

    private struct CacheControl: Encodable {
        let type: String = "ephemeral"
    }

    private struct ImageURLPayload: Encodable {
        let url: String
    }

    private enum ContentPart: Encodable {
        case text(String, cacheControl: CacheControl?)
        case imageURL(String)

        private enum CodingKeys: String, CodingKey {
            case type
            case text
            case cacheControl = "cache_control"
            case imageURL = "image_url"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .text(text, cacheControl):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
                try container.encodeIfPresent(cacheControl, forKey: .cacheControl)
            case let .imageURL(url):
                try container.encode("image_url", forKey: .type)
                try container.encode(ImageURLPayload(url: url), forKey: .imageURL)
            }
        }
    }

    private struct CacheableChatMessage: Encodable {
        enum Content: Encodable {
            case text(String)
            case parts([ContentPart])

            func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case let .text(value):
                    try container.encode(value)
                case let .parts(parts):
                    try container.encode(parts)
                }
            }
        }

        let role: String
        let content: Content
    }

    private struct CacheableChatRequestBody: Encodable {
        let model: String
        let messages: [CacheableChatMessage]
        let maxTokens: Int?
        let temperature: Double?
        let stream: Bool
        let streamOptions: [String: Bool]?

        private enum CodingKeys: String, CodingKey {
            case model
            case messages
            case maxTokens = "max_tokens"
            case temperature
            case stream
            case streamOptions = "stream_options"
        }
    }

    private static func hasCacheableContent(in aiMessage: RepoPromptDomainRuntime.AIMessage) -> Bool {
        !aiMessage.systemPrompt.isEmpty
            || aiMessage.buildCacheableTailBlocks().contains(where: \.isCacheBreakpoint)
            || aiMessage.conversationMessages.count > 1
    }

    package static func buildCacheableRequestBody(
        for aiMessage: RepoPromptDomainRuntime.AIMessage,
        modelName: String,
        maxTokens: Int?,
        temperature: Double?,
        stream: Bool
    ) throws -> Data {
        var remainingBreakpoints = maxExplicitCacheBreakpoints
        var messages: [CacheableChatMessage] = []

        if !aiMessage.systemPrompt.isEmpty {
            let cache: CacheControl? = remainingBreakpoints > 0 ? CacheControl() : nil
            if cache != nil { remainingBreakpoints -= 1 }
            messages.append(CacheableChatMessage(
                role: "system",
                content: .parts([.text(aiMessage.systemPrompt, cacheControl: cache)])
            ))
        }

        let planned = try AttachmentEncoding.plan(aiMessage.attachments, route: .openAIChat)
        let tailBlocks = aiMessage.buildCacheableTailBlocks()
        let firstUserIndex = aiMessage.conversationMessages.firstIndex { $0.role == .user }
        let lastUserIndex = aiMessage.conversationMessages.lastIndex { $0.role == .user }
        let lastTurnIndex = aiMessage.conversationMessages.indices.last
        let priorTurnCacheIndex: Int? = aiMessage.conversationMessages.count > 1
            ? lastTurnIndex.map { $0 - 1 }
            : nil

        for (index, entry) in aiMessage.conversationMessages.enumerated() {
            let role = (entry.role == .user) ? "user" : "assistant"
            let includeTail = (index == firstUserIndex) && !tailBlocks.isEmpty
            let isLastUser = (entry.role == .user) && (index == lastUserIndex)
            let includeAttachments = isLastUser && !planned.isEmpty
            let shouldCachePriorTurn = (index == priorTurnCacheIndex)

            let bodyText = isLastUser
                ? AttachmentEncoding.prependingInlineText(of: planned, to: entry.content)
                : entry.content

            if !includeTail, !includeAttachments, !shouldCachePriorTurn {
                messages.append(CacheableChatMessage(role: role, content: .text(bodyText)))
                continue
            }

            var parts: [ContentPart] = []

            if includeTail {
                for block in tailBlocks where !block.text.isEmpty {
                    let cache: CacheControl? = (block.isCacheBreakpoint && remainingBreakpoints > 0) ? CacheControl() : nil
                    if cache != nil { remainingBreakpoints -= 1 }
                    parts.append(.text(block.text, cacheControl: cache))
                }
            }

            if !bodyText.isEmpty {
                let cache: CacheControl? = (shouldCachePriorTurn && remainingBreakpoints > 0) ? CacheControl() : nil
                if cache != nil { remainingBreakpoints -= 1 }
                parts.append(.text(bodyText, cacheControl: cache))
            }

            if includeAttachments {
                for item in planned {
                    switch item.delivery {
                    case let .nativeImage(mediaType, data):
                        let dataURL = AttachmentEncoding.dataURL(mimeType: mediaType.rawValue, data: data)
                        guard URL(string: dataURL) != nil else {
                            throw AttachmentEncodingInvariant.unencodable(fileName: item.attachment.fileName, route: .openAIChat)
                        }
                        if let annotation = item.titleAnnotation {
                            parts.append(.text(annotation, cacheControl: nil))
                        }
                        parts.append(.imageURL(dataURL))
                    case .inlineText:
                        break
                    case .nativeDocument:
                        throw item.undeclaredRung(on: .openAIChat)
                    }
                }
            }

            if parts.isEmpty {
                messages.append(CacheableChatMessage(role: role, content: .text("")))
            } else {
                messages.append(CacheableChatMessage(role: role, content: .parts(parts)))
            }
        }

        let body = CacheableChatRequestBody(
            model: modelName,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            stream: stream,
            streamOptions: stream ? ["include_usage": true] : nil
        )
        return try JSONEncoder().encode(body)
    }

    private func makeExplicitCacheRequest(body: Data, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: Self.endpointURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(cachedApiKey)", forHTTPHeaderField: "Authorization")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = body
        return request
    }

    private func completeWithExplicitCacheControl(
        aiMessage: RepoPromptDomainRuntime.AIMessage,
        modelName: String,
        maxTokens: Int?,
        temperature: Double?
    ) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let body = try Self.buildCacheableRequestBody(
            for: aiMessage,
            modelName: modelName,
            maxTokens: maxTokens,
            temperature: temperature,
            stream: false
        )
        let transport = getTransport()
        let request = makeExplicitCacheRequest(body: body, headers: transport.headers)
        let (data, response) = try await transport.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIProviderError.invalidResponse(detail: "Invalid response from OpenRouter.")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let errorDetail = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw APIError.responseUnsuccessful(description: errorDetail, statusCode: http.statusCode)
        }
        let completion = try JSONDecoder().decode(ChatCompletionObject.self, from: data)
        let choice = completion.choices?.first
        let content = choice?.message?.content ?? ""
        let completionOutcome = openAIChatCompletionOutcome(choice?.finishReason)
            ?? .incomplete(reason: "missing_finish_reason")
        return RepoPromptDomainRuntime.AICompletionResult(
            text: content,
            promptTokens: completion.usage?.promptTokens,
            completionTokens: completion.usage?.completionTokens,
            cacheReadTokens: completion.usage?.promptTokensDetails?.cachedTokens,
            cost: completion.usage?.cost,
            completionOutcome: completionOutcome
        )
    }

    private func streamWithExplicitCacheControl(
        aiMessage: RepoPromptDomainRuntime.AIMessage,
        modelName: String,
        maxTokens: Int?,
        temperature: Double?
    ) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        let body = try Self.buildCacheableRequestBody(
            for: aiMessage,
            modelName: modelName,
            maxTokens: maxTokens,
            temperature: temperature,
            stream: true
        )
        let transport = getTransport()
        let request = makeExplicitCacheRequest(body: body, headers: transport.headers)
        let (bytes, response) = try await transport.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIProviderError.invalidResponse(detail: "Invalid response from OpenRouter.")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            var errorBytes = Data()
            for try await byte in bytes {
                errorBytes.append(byte)
                if errorBytes.count >= 16384 { break }
            }
            let errorDetail = String(data: errorBytes, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw APIError.responseUnsuccessful(description: errorDetail, statusCode: http.statusCode)
        }

        print("Model: \(modelName)")

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let decoder = JSONDecoder()
                    let byteCounter = ProviderStreamByteCounter()
                    var promptTokens: Int? = nil
                    var completionTokens: Int? = nil
                    var cacheReadTokens: Int? = nil
                    var cost: Double? = nil
                    var observedCompletionOutcome: AIProviderCompletionOutcome?
                    var pendingEventName: String?

                    for try await line in ProviderSSELines(base: bytes, counter: byteCounter) {
                        if Task.isCancelled { break }
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty {
                            pendingEventName = nil
                            continue
                        }
                        if trimmed.hasPrefix(":") { continue }
                        if trimmed.hasPrefix("event:") {
                            pendingEventName = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                            continue
                        }
                        guard trimmed.hasPrefix("data:") else { continue }
                        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        if let inBandError = ProviderInBandStreamError.parse(
                            payload: payload,
                            isErrorEvent: pendingEventName?.lowercased() == "error"
                        ) {
                            throw AIProviderError.invalidResponse(detail: inBandError.detail)
                        }
                        let chunk = try decoder.decode(ChatCompletionChunkObject.self, from: Data(payload.utf8))
                        let choice = chunk.choices?.first
                        let content = choice?.delta?.content
                        let reasoning = choice?.delta?.reasoningContent
                        let finishReason = choice?.finishReason

                        if let usage = chunk.usage {
                            promptTokens = usage.promptTokens
                            completionTokens = usage.completionTokens
                            if let cached = usage.promptTokensDetails?.cachedTokens {
                                cacheReadTokens = cached
                            }
                            cost = usage.cost
                        }

                        if let c = content, !c.isEmpty {
                            continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: c, reasoning: reasoning, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cost: cost))
                        } else if let r = reasoning, !r.isEmpty {
                            continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: nil, reasoning: r))
                        }
                        if let completionOutcome = openAIChatCompletionOutcome(finishReason) {
                            observedCompletionOutcome = completionOutcome
                        }
                    }

                    switch observedCompletionOutcome {
                    case .completed:
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cost: cost))
                    case let .incomplete(reason):
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: promptTokens, completionTokens: completionTokens, cacheReadTokens: cacheReadTokens, cost: cost, stopReason: reason))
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

    /// Tests if the given API key is valid by issuing a short query
    package func testAPIKey(model: AIModel? = nil) async throws -> Bool {
        let testMessage = RepoPromptDomainRuntime.AIMessage(systemPrompt: "You are a helpful assistant.", userMessage: "Say hello")
        let testModel = model ?? .openrouterGpt5

        do {
            // We can do a streaming test or a completion test. Let's do streaming to see if it's correct.
            let stream = try await streamMessage(testMessage, model: testModel, maxTokens: nil)
            var response = ""

            for try await result in stream {
                if let text = result.text {
                    response += text
                }
                if result.type == "message_stop" {
                    break
                }
            }

            return response.lowercased().contains("hello")
        } catch {
            print("OpenRouter API Key Test Failed: \(error)")
            return false
        }
    }

    package func dispose() async {
        // No special cleanup needed
    }
}
