import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import SwiftOpenAI

package class OpenRouterProvider: AIProvider {
    private static let endpointURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

    private struct CachedTransport {
        let headers: [String: String]
        let service: OpenAIService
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
        return normalized.hasPrefix("anthropic/claude-") || normalized.hasPrefix("google/gemini-")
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
            let transport = CachedTransport(headers: headers, service: service)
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
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, cacheCreationTokens: result.cacheCreationTokens, cost: result.cost))
                case let .incomplete(reason):
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, cacheCreationTokens: result.cacheCreationTokens, cost: result.cost, stopReason: reason))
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
            let body = try Self.buildCacheableRequestBody(
                for: aiMessage,
                modelName: resolvedModelName,
                maxTokens: effectiveMaxTokens,
                temperature: effectiveTemperature,
                stream: true
            )
            let transport = getTransport()
            let request = makeExplicitCacheRequest(body: body, headers: transport.headers)
            return try await OpenAIChatTransport.stream(service: transport.service, request: request)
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
            let task = Task {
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
                            promptTokens = usage.promptTokens ?? promptTokens
                            completionTokens = usage.completionTokens ?? completionTokens
                            if let cached = usage.promptTokensDetails?.cachedTokens {
                                cacheReadTokens = cached
                            }
                            cost = usage.cost ?? cost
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

    package func completeMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: AIModel, maxTokens: Int?) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        let resolvedModelName = host.modelName(for: model)
        let config = getConfiguration()
        let effectiveMaxTokens = config.useCustomSettings ? (maxTokens ?? config.baseConfig.maxTokens) : maxTokens
        let effectiveTemperature = host.effectiveTemperature(for: aiMessage, model: model)

        let completion: ChatCompletionObject
        let cacheCreation: Int?
        if Self.supportsExplicitCacheControl(modelName: resolvedModelName),
           Self.hasCacheableContent(in: aiMessage)
        {
            let body = try Self.buildCacheableRequestBody(
                for: aiMessage,
                modelName: resolvedModelName,
                maxTokens: effectiveMaxTokens,
                temperature: effectiveTemperature,
                stream: false
            )
            let transport = getTransport()
            let request = makeExplicitCacheRequest(body: body, headers: transport.headers)
            let (data, response) = try await transport.service.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AIProviderError.invalidResponse(detail: "Invalid response from OpenRouter.")
            }
            guard (200 ..< 300).contains(http.statusCode) else {
                throw OpenAIChatTransport.responseError(status: http.statusCode, data: data)
            }
            let decoded = try transport.service.decoder.decode(ChatCompletionPayload<ChatCompletionObject>.self, from: data)
            completion = decoded.value
            cacheCreation = decoded.cacheWriteTokens
        } else {
            let parameters = try ChatCompletionParameters(
                messages: aiMessage.openAIChatMessages(embedSystemPrompt: false),
                model: .custom(resolvedModelName),
                maxTokens: effectiveMaxTokens,
                temperature: effectiveTemperature
            )
            completion = try await getTransport().service.startChat(parameters: parameters)
            cacheCreation = nil
        }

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
            cacheCreationTokens: cacheCreation,
            cost: cost,
            completionOutcome: completionOutcome
        )
    }

    private static func hasCacheableContent(in aiMessage: RepoPromptDomainRuntime.AIMessage) -> Bool {
        !aiMessage.systemPrompt.isEmpty
            || aiMessage.buildCacheableTailBlocks().contains(where: \.isCacheBreakpoint)
            || aiMessage.conversationMessages.count > 1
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
