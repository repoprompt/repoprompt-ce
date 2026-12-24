import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import SwiftAnthropic

package class AnthropicProvider: AIProvider {
    private let service: AnthropicService
    private let host: any AnthropicHTTPHost

    package init(apiKey: String, host: any AnthropicHTTPHost, httpClient: SwiftAnthropic.HTTPClient? = nil, betaHeaders: [String] = ["messages-2023-12-15", "prompt-caching-2024-07-31", "output-128k-2025-02-19"]) {
        self.host = host
        service = AnthropicServiceFactory.service(apiKey: apiKey, betaHeaders: betaHeaders, httpClient: httpClient)
    }

    package static func isSuccessfulCompletionStopReason(_ stopReason: String) -> Bool {
        switch stopReason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "end_turn", "stop_sequence":
            true
        default:
            false
        }
    }

    package static func makeMessages(for aiMessage: RepoPromptDomainRuntime.AIMessage) throws -> [MessageParameter.Message] {
        let planned = try AttachmentEncoding.plan(aiMessage.attachments, route: .anthropicMessages)
        let tail = aiMessage.conversationTail()
        let firstUserIndex = aiMessage.conversationMessages.firstIndex { $0.role == .user }
        let lastUserIndex = aiMessage.conversationMessages.lastIndex { $0.role == .user }
        // Anthropic enforces at most 4 cache_control breakpoints per request. The system prompt
        // consumes 1 breakpoint when non-empty, leaving up to 3 for message content blocks.
        var remainingBreakpoints = aiMessage.systemPrompt.isEmpty ? 4 : 3
        let priorTurnCacheIndex: Int? = if let firstUserIndex, let lastUserIndex, lastUserIndex > firstUserIndex {
            lastUserIndex - 1
        } else {
            nil
        }

        func userContent(
            _ blocks: [PromptTailBlock], body: String, attachments: [PlannedAttachment]
        ) throws -> MessageParameter.Message.Content {
            var objects: [MessageParameter.Message.Content.ContentObject] = []
            for block in blocks where !block.text.isEmpty {
                if block.isCacheBreakpoint, remainingBreakpoints > 0 {
                    remainingBreakpoints -= 1
                    objects.append(.cache(MessageParameter.Cache(
                        type: .text, text: block.text,
                        cacheControl: MessageParameter.CacheControl(type: .ephemeral)
                    )))
                } else {
                    objects.append(.text(block.text))
                }
            }
            let text = AttachmentEncoding.prependingInlineText(of: attachments, to: body)
            if !text.isEmpty { objects.append(.text(text)) }
            let nativeCount = try Self.appendNativeAttachments(of: attachments, to: &objects)
            return blocks.isEmpty && nativeCount == 0 ? .text(text) : .list(objects)
        }

        var messages: [MessageParameter.Message] = []
        messages.reserveCapacity(aiMessage.conversationMessages.count + 1)
        for (index, entry) in aiMessage.conversationMessages.enumerated() {
            if entry.role == .user {
                let blocks = (index == firstUserIndex ? tail.prefix : []) + (index == lastUserIndex ? tail.turn : [])
                let content = try userContent(
                    blocks, body: entry.content, attachments: index == lastUserIndex ? planned : []
                )
                messages.append(MessageParameter.Message(role: .user, content: content))
            } else if index == priorTurnCacheIndex, remainingBreakpoints > 0, !entry.content.isEmpty {
                remainingBreakpoints -= 1
                messages.append(MessageParameter.Message(
                    role: .assistant,
                    content: .list([
                        .cache(MessageParameter.Cache(
                            type: .text, text: entry.content,
                            cacheControl: MessageParameter.CacheControl(type: .ephemeral)
                        ))
                    ])
                ))
            } else {
                messages.append(MessageParameter.Message(role: .assistant, content: .text(entry.content)))
            }
        }

        if lastUserIndex == nil, !planned.isEmpty || (messages.isEmpty && (!tail.prefix.isEmpty || !tail.turn.isEmpty)) {
            let content = try userContent(tail.prefix + tail.turn, body: "", attachments: planned)
            messages.append(MessageParameter.Message(role: .user, content: content))
        }
        return messages
    }

    @discardableResult
    private static func appendNativeAttachments(
        of planned: [PlannedAttachment],
        to blocks: inout [MessageParameter.Message.Content.ContentObject]
    ) throws -> Int {
        var nativeCount = 0
        for item in planned {
            switch item.delivery {
            case let .nativeImage(imageType, data):
                if let annotation = item.titleAnnotation {
                    blocks.append(.text(annotation))
                }
                let mediaType: MessageParameter.Message.Content.ImageSource.MediaType = switch imageType {
                case .png: .png
                case .jpeg: .jpeg
                case .gif: .gif
                case .webp: .webp
                }
                blocks.append(.image(.init(
                    type: .base64,
                    mediaType: mediaType,
                    data: data.base64EncodedString()
                )))
                nativeCount += 1
            case let .nativeDocument(data):
                try blocks.append(.document(.pdf(
                    base64Data: data.base64EncodedString(),
                    title: item.attachment.normalizedTitle ?? item.attachment.fileName
                )))
                nativeCount += 1
            case .inlineText:
                break
            }
        }
        return nativeCount
    }

    private func createSystemParameter(systemPrompt: String) -> MessageParameter.System {
        .list([
            MessageParameter.Cache(
                type: .text,
                text: systemPrompt,
                cacheControl: MessageParameter.CacheControl(type: .ephemeral)
            )
        ])
    }

    /// Anthropic reports uncached input, cache creation and cache reads separately.
    /// A delta can contain only output usage, so preserve each previously reported field.
    private struct MessageUsage {
        private var uncachedInput: Int?
        private(set) var cacheCreation: Int?
        private(set) var cacheRead: Int?
        private(set) var completion: Int?

        var prompt: Int? {
            guard uncachedInput != nil || cacheCreation != nil || cacheRead != nil else { return nil }
            let partial = (uncachedInput ?? 0).addingReportingOverflow(cacheCreation ?? 0)
            let total = partial.partialValue.addingReportingOverflow(cacheRead ?? 0)
            return partial.overflow || total.overflow ? nil : total.partialValue
        }

        mutating func update(_ usage: MessageResponse.Usage?) {
            guard let usage else { return }
            if let input = usage.inputTokens, input >= 0 { uncachedInput = input }
            if let created = usage.cacheCreationInputTokens, created >= 0 { cacheCreation = created }
            if let read = usage.cacheReadInputTokens, read >= 0 { cacheRead = read }
            let thinking = usage.thinkingTokens ?? 0
            let output = usage.outputTokens.addingReportingOverflow(thinking)
            guard usage.outputTokens >= 0, thinking >= 0, !output.overflow else { return }
            if output.partialValue > 0 || completion == nil {
                completion = output.partialValue
            }
        }
    }

    package func streamMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: AIModel, maxTokens: Int? = nil) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        // Check if streaming is enabled for the model
        if !host.canStream(for: model) {
            let result = try await completeMessage(aiMessage, model: model, maxTokens: maxTokens)
            return AsyncThrowingStream { continuation in
                continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: result.text, reasoning: nil, promptTokens: nil, completionTokens: nil))
                switch result.completionOutcome {
                case .completed:
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, cacheCreationTokens: result.cacheCreationTokens, contextUsedTokens: result.promptTokens))
                case let .incomplete(reason):
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, cacheReadTokens: result.cacheReadTokens, cacheCreationTokens: result.cacheCreationTokens, stopReason: reason, contextUsedTokens: result.promptTokens))
                }
                continuation.finish()
            }
        }
        guard !aiMessage.systemPrompt.isEmpty else {
            throw AIProviderError.invalidSystemPrompt
        }

        // Get the model name and strip thinking suffix if present
        let modelName = host.modelName(for: model)
        let baseModelName: String
        let isThinkingMode: Bool
        let thinkingBudget: Int
        var overrideMaxTokens = 8192

        if modelName.hasSuffix("-thinking-max") {
            baseModelName = String(modelName.dropLast("-thinking-max".count))
            isThinkingMode = true
            thinkingBudget = 32000
            overrideMaxTokens = 64000
        } else if modelName.hasSuffix("-thinking") {
            baseModelName = String(modelName.dropLast("-thinking".count))
            isThinkingMode = true
            // Check if it's Opus thinking (different budget)
            if modelName.contains("opus") {
                thinkingBudget = 16000
                overrideMaxTokens = 32000
            } else {
                // Sonnet thinking
                thinkingBudget = 16000
                overrideMaxTokens = 64000
            }
        } else {
            baseModelName = modelName
            isThinkingMode = false
            thinkingBudget = 0
        }

        let adaptiveThinkingOnly = Self.usesAdaptiveThinkingOnly(baseModelName)
        if adaptiveThinkingOnly {
            // Adaptive thinking consumes output tokens; leave room for reasoning plus the answer.
            overrideMaxTokens = Self.adaptiveStreamingMaxTokens
        }

        let anthropicModel = SwiftAnthropic.Model.other(baseModelName)

        // Use your existing helper functions
        let systemParameter = createSystemParameter(systemPrompt: aiMessage.systemPrompt)
        let messages = try Self.makeMessages(for: aiMessage)

        var temperature: Double? = 0
        // Skip temperature setting for thinking models; Claude 5.x rejects sampling parameters.
        if isThinkingMode || adaptiveThinkingOnly {
            temperature = nil
        }
        // Apply user-defined temperature if override is enabled (for non-thinking models)
        else if let messageTemperature = host.effectiveTemperature(for: aiMessage, model: model) {
            temperature = messageTemperature
        }

        // Create parameters with thinking mode if needed
        let parameters = MessageParameter(
            model: anthropicModel,
            messages: messages,
            maxTokens: overrideMaxTokens,
            system: systemParameter,
            stream: true,
            temperature: temperature,
            thinking: isThinkingMode && !adaptiveThinkingOnly ? MessageParameter.Thinking(budgetTokens: thinkingBudget) : nil
        )

        let stream = try await service.streamMessage(parameters)

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // Track current thinking content
                    var currentThinking = ""
                    var usage = MessageUsage()
                    var observedStopReason: String?
                    var didObserveMessageStop = false

                    for try await result in stream {
                        try Task.checkCancellation()
                        var reasoning: String? = nil
                        var shouldYieldEvent = true

                        // Handle different stream events
                        switch result.streamEvent {
                        case .messageStart:
                            usage.update(result.message?.usage)

                        case .contentBlockStart:
                            // Check if this is a thinking block starting
                            if let contentBlock = result.contentBlock, contentBlock.type == "thinking" {
                                if let thinking = contentBlock.thinking {
                                    currentThinking = thinking
                                    reasoning = thinking
                                }
                            }

                        case .contentBlockDelta:
                            // Check for thinking delta updates
                            if let delta = result.delta, delta.type == "thinking_delta" {
                                if let thinking = delta.thinking {
                                    reasoning = thinking
                                }
                            }

                        case .contentBlockStop:
                            // If we're stopping a thinking block, include the final thinking
                            if currentThinking.count > 0 {
                                reasoning = currentThinking
                                currentThinking = ""
                            }

                        case .messageDelta:
                            if let stopReason = result.delta?.stopReason?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !stopReason.isEmpty
                            {
                                observedStopReason = stopReason
                            }
                            usage.update(result.usage)

                        case .messageStop:
                            didObserveMessageStop = true
                            shouldYieldEvent = false
                            usage.update(result.usage)

                        default:
                            break
                        }

                        // Create RepoPromptDomainRuntime.AIStreamResult with text and reasoning
                        let aiResult = RepoPromptDomainRuntime.AIStreamResult(
                            type: result.type,
                            text: result.contentBlock?.text ?? result.delta?.text,
                            reasoning: reasoning,
                            promptTokens: usage.prompt,
                            completionTokens: usage.completion,
                            cacheReadTokens: usage.cacheRead,
                            cacheCreationTokens: usage.cacheCreation,
                            contextUsedTokens: usage.prompt
                        )

                        if shouldYieldEvent {
                            continuation.yield(aiResult)
                        }
                    }

                    if didObserveMessageStop {
                        let stopReason = observedStopReason ?? "missing_stop_reason"
                        let type = Self.isSuccessfulCompletionStopReason(stopReason)
                            ? "message_stop"
                            : RepoPromptDomainRuntime.AIStreamResult.incompleteType
                        continuation.yield(RepoPromptDomainRuntime.AIStreamResult(
                            type: type,
                            text: nil,
                            reasoning: nil,
                            promptTokens: usage.prompt,
                            completionTokens: usage.completion,
                            cacheReadTokens: usage.cacheRead,
                            cacheCreationTokens: usage.cacheCreation,
                            stopReason: stopReason,
                            contextUsedTokens: usage.prompt
                        ))
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    package func completeMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: AIModel, maxTokens: Int? = nil) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        // Get the model name and strip thinking suffix if present
        let modelName = host.modelName(for: model)
        let baseModelName: String
        let isThinkingMode: Bool
        let thinkingBudget: Int
        var overrideMaxTokens = maxTokens ?? 4096

        if modelName.hasSuffix("-thinking-max") {
            baseModelName = String(modelName.dropLast("-thinking-max".count))
            isThinkingMode = true
            thinkingBudget = 32000
            if maxTokens == nil { overrideMaxTokens = 64000 }
        } else if modelName.hasSuffix("-thinking") {
            baseModelName = String(modelName.dropLast("-thinking".count))
            isThinkingMode = true
            // Check if it's Opus thinking (different budget)
            if modelName.contains("opus") {
                thinkingBudget = 16000
                if maxTokens == nil { overrideMaxTokens = 32000 }
            } else {
                // Sonnet thinking
                thinkingBudget = 16000
                if maxTokens == nil { overrideMaxTokens = 64000 }
            }
        } else {
            baseModelName = modelName
            isThinkingMode = false
            thinkingBudget = 0
        }

        let adaptiveThinkingOnly = Self.usesAdaptiveThinkingOnly(baseModelName)
        if adaptiveThinkingOnly, maxTokens == nil {
            overrideMaxTokens = Self.adaptiveNonStreamingMaxTokens
        }

        let anthropicModel = SwiftAnthropic.Model.other(baseModelName)
        return try await completeMessage(
            aiMessage,
            model: anthropicModel,
            maxTokens: overrideMaxTokens,
            isThinkingMode: isThinkingMode && !adaptiveThinkingOnly,
            thinkingBudget: thinkingBudget
        )
    }

    static let adaptiveStreamingMaxTokens = 64000
    static let adaptiveNonStreamingMaxTokens = 16000

    /// Claude 5.x-generation models (Sonnet 5/5.5, Opus 5/5.5, Fable, Mythos) accept only adaptive
    /// thinking: `thinking.budget_tokens` and sampling parameters such as `temperature` return 400.
    /// Omitting `thinking` runs adaptive thinking at the model's default effort.
    package static func usesAdaptiveThinkingOnly(_ modelName: String) -> Bool {
        let normalized = modelName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = ["claude-fable-", "claude-mythos-", "claude-opus-5", "claude-sonnet-5"]
        return prefixes.contains { normalized.hasPrefix($0) }
    }

    private func completeMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: SwiftAnthropic.Model, maxTokens: Int? = nil, isThinkingMode: Bool = false, thinkingBudget: Int = 0) async throws -> RepoPromptDomainRuntime.AICompletionResult {
        guard !aiMessage.systemPrompt.isEmpty else {
            throw AIProviderError.invalidSystemPrompt
        }

        let systemParameter = createSystemParameter(systemPrompt: aiMessage.systemPrompt)
        let messages = try Self.makeMessages(for: aiMessage)

        let parameters = MessageParameter(
            model: model,
            messages: messages,
            maxTokens: maxTokens ?? 4096,
            system: systemParameter,
            stream: false,
            thinking: isThinkingMode ? MessageParameter.Thinking(budgetTokens: thinkingBudget) : nil
        )

        let response = try await service.createMessage(parameters)

        let text = response.content.compactMap { contentItem in
            switch contentItem {
            case let .text(text, _):
                text
            case .toolUse:
                nil
            case let .thinking(thinking):
                thinking.thinking
            case .serverToolUse:
                nil
            case .webSearchToolResult:
                nil
            case .toolResult:
                nil
            case .codeExecutionToolResult:
                nil
            }
        }.joined()

        var usage = MessageUsage()
        usage.update(response.usage)

        let stopReason = response.stopReason ?? "missing_stop_reason"
        let completionOutcome: AIProviderCompletionOutcome = Self.isSuccessfulCompletionStopReason(stopReason)
            ? .completed
            : .incomplete(reason: stopReason)

        return RepoPromptDomainRuntime.AICompletionResult(
            text: text,
            promptTokens: usage.prompt,
            completionTokens: usage.completion,
            cacheReadTokens: usage.cacheRead,
            cacheCreationTokens: usage.cacheCreation,
            completionOutcome: completionOutcome
        )
    }

    package func testAPIKey() async throws -> Bool {
        let testMessage = RepoPromptDomainRuntime.AIMessage(systemPrompt: "You are a helpful assistant.", userMessage: "Say hello")
        let result = try await completeMessage(testMessage, model: .claude3Haiku)
        return result.text.lowercased().contains("hello")
    }
}
