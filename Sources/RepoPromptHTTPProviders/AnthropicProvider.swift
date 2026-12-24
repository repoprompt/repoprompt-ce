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
        let tailBlocks = aiMessage.buildCacheableTailBlocks()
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

        var messages: [MessageParameter.Message] = []
        messages.reserveCapacity(aiMessage.conversationMessages.count + 1)

        for (idx, entry) in aiMessage.conversationMessages.enumerated() {
            let role: MessageParameter.Message.Role = (entry.role == .user) ? .user : .assistant
            let isFirstUser = entry.role == .user && idx == firstUserIndex
            let isLastUser = entry.role == .user && idx == lastUserIndex
            let body = isLastUser
                ? AttachmentEncoding.prependingInlineText(of: planned, to: entry.content)
                : entry.content

            if isFirstUser, !tailBlocks.isEmpty {
                var objects: [MessageParameter.Message.Content.ContentObject] = []
                objects.reserveCapacity(tailBlocks.count + 1 + planned.count)
                for block in tailBlocks where !block.text.isEmpty {
                    if block.isCacheBreakpoint, remainingBreakpoints > 0 {
                        remainingBreakpoints -= 1
                        objects.append(.cache(MessageParameter.Cache(
                            type: .text,
                            text: block.text,
                            cacheControl: MessageParameter.CacheControl(type: .ephemeral)
                        )))
                    } else {
                        objects.append(.text(block.text))
                    }
                }
                if !body.isEmpty {
                    objects.append(.text(body))
                }
                if isLastUser {
                    try Self.appendNativeAttachments(of: planned, to: &objects)
                }
                messages.append(MessageParameter.Message(role: role, content: .list(objects)))
            } else if isLastUser {
                let content = try Self.userContent(text: body, planned: planned)
                messages.append(MessageParameter.Message(role: role, content: content))
            } else if idx == priorTurnCacheIndex, remainingBreakpoints > 0, !body.isEmpty {
                remainingBreakpoints -= 1
                messages.append(MessageParameter.Message(
                    role: role,
                    content: .list([
                        .cache(MessageParameter.Cache(
                            type: .text,
                            text: body,
                            cacheControl: MessageParameter.CacheControl(type: .ephemeral)
                        ))
                    ])
                ))
            } else {
                messages.append(MessageParameter.Message(role: role, content: .text(body)))
            }
        }

        if lastUserIndex == nil, !planned.isEmpty || (!tailBlocks.isEmpty && messages.isEmpty) {
            var objects: [MessageParameter.Message.Content.ContentObject] = []
            for block in tailBlocks where !block.text.isEmpty {
                if block.isCacheBreakpoint, remainingBreakpoints > 0 {
                    remainingBreakpoints -= 1
                    objects.append(.cache(MessageParameter.Cache(
                        type: .text,
                        text: block.text,
                        cacheControl: MessageParameter.CacheControl(type: .ephemeral)
                    )))
                } else {
                    objects.append(.text(block.text))
                }
            }
            let inlineText = AttachmentEncoding.prependingInlineText(of: planned, to: "")
            if !inlineText.isEmpty {
                objects.append(.text(inlineText))
            }
            try Self.appendNativeAttachments(of: planned, to: &objects)
            messages.append(MessageParameter.Message(role: .user, content: .list(objects)))
        }

        return messages
    }

    private static func userContent(
        text: String,
        planned: [PlannedAttachment]
    ) throws -> MessageParameter.Message.Content {
        var blocks: [MessageParameter.Message.Content.ContentObject] = []
        // Anthropic rejects empty text blocks.
        if !text.isEmpty {
            blocks.append(.text(text))
        }
        let nativeCount = try Self.appendNativeAttachments(of: planned, to: &blocks)
        return nativeCount == 0 ? .text(text) : .list(blocks)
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

    package func streamMessage(_ aiMessage: RepoPromptDomainRuntime.AIMessage, model: AIModel, maxTokens: Int? = nil) async throws -> AsyncThrowingStream<RepoPromptDomainRuntime.AIStreamResult, Error> {
        // Check if streaming is enabled for the model
        if !host.canStream(for: model) {
            let result = try await completeMessage(aiMessage, model: model, maxTokens: maxTokens)
            return AsyncThrowingStream { continuation in
                continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: result.text, reasoning: nil, promptTokens: nil, completionTokens: nil))
                switch result.completionOutcome {
                case .completed:
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: "message_stop", text: nil, reasoning: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens))
                case let .incomplete(reason):
                    continuation.yield(RepoPromptDomainRuntime.AIStreamResult(type: RepoPromptDomainRuntime.AIStreamResult.incompleteType, text: nil, promptTokens: result.promptTokens, completionTokens: result.completionTokens, stopReason: reason))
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
            Task {
                do {
                    // Track current thinking content
                    var currentThinking = ""
                    // Track token counts across message_start, message_delta, and message_stop.
                    // Anthropic sends input + cache usage on message_start and output usage on
                    // message_delta; never overwrite previously captured input/cache counts with nil.
                    var uncachedInputTokens: Int? = nil
                    var cacheCreationTokens: Int? = nil
                    var cacheReadTokens: Int? = nil
                    var promptTokens: Int? = nil
                    var completionTokens: Int? = nil
                    var observedStopReason: String?
                    var didObserveMessageStop = false

                    func mergeUsage(_ usage: MessageResponse.Usage?) {
                        guard let usage else { return }
                        if let input = usage.inputTokens {
                            uncachedInputTokens = input
                        }
                        if let created = usage.cacheCreationInputTokens {
                            cacheCreationTokens = created
                        }
                        if let read = usage.cacheReadInputTokens {
                            cacheReadTokens = read
                        }
                        if uncachedInputTokens != nil || cacheCreationTokens != nil || cacheReadTokens != nil {
                            promptTokens = (uncachedInputTokens ?? 0) + (cacheCreationTokens ?? 0) + (cacheReadTokens ?? 0)
                        }
                        let output = usage.outputTokens + (usage.thinkingTokens ?? 0)
                        if output > 0 || completionTokens == nil {
                            completionTokens = output
                        }
                    }

                    for try await result in stream {
                        var reasoning: String? = nil
                        var shouldYieldEvent = true

                        // Handle different stream events
                        switch result.streamEvent {
                        case .messageStart:
                            mergeUsage(result.message?.usage)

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
                            mergeUsage(result.usage)

                        case .messageStop:
                            didObserveMessageStop = true
                            shouldYieldEvent = false
                            mergeUsage(result.usage)

                        default:
                            break
                        }

                        // Create RepoPromptDomainRuntime.AIStreamResult with text and reasoning
                        let aiResult = RepoPromptDomainRuntime.AIStreamResult(
                            type: result.type,
                            text: result.contentBlock?.text ?? result.delta?.text,
                            reasoning: reasoning,
                            promptTokens: promptTokens,
                            completionTokens: completionTokens,
                            cacheReadTokens: cacheReadTokens,
                            cacheCreationTokens: cacheCreationTokens,
                            contextUsedTokens: promptTokens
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
                            promptTokens: promptTokens,
                            completionTokens: completionTokens,
                            cacheReadTokens: cacheReadTokens,
                            cacheCreationTokens: cacheCreationTokens,
                            stopReason: stopReason,
                            contextUsedTokens: promptTokens
                        ))
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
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

        // Extract token counts from the response (Anthropic reports uncached input,
        // cache creation, and cache read tokens separately).
        let uncachedInputTokens = response.usage.inputTokens
        let cacheCreationTokens = response.usage.cacheCreationInputTokens
        let cacheReadTokens = response.usage.cacheReadInputTokens
        let promptTokens: Int? = if uncachedInputTokens != nil || cacheCreationTokens != nil || cacheReadTokens != nil {
            (uncachedInputTokens ?? 0) + (cacheCreationTokens ?? 0) + (cacheReadTokens ?? 0)
        } else {
            nil
        }
        // Combine outputTokens and thinkingTokens for completion tokens
        let outputTokens = response.usage.outputTokens
        let thinkingTokens = response.usage.thinkingTokens ?? 0
        let completionTokens = outputTokens + thinkingTokens

        let stopReason = response.stopReason ?? "missing_stop_reason"
        let completionOutcome: AIProviderCompletionOutcome = Self.isSuccessfulCompletionStopReason(stopReason)
            ? .completed
            : .incomplete(reason: stopReason)

        return RepoPromptDomainRuntime.AICompletionResult(
            text: text,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cacheReadTokens: cacheReadTokens,
            cacheCreationTokens: cacheCreationTokens,
            completionOutcome: completionOutcome
        )
    }

    package func testAPIKey() async throws -> Bool {
        let testMessage = RepoPromptDomainRuntime.AIMessage(systemPrompt: "You are a helpful assistant.", userMessage: "Say hello")
        let result = try await completeMessage(testMessage, model: .claude3Haiku)
        return result.text.lowercased().contains("hello")
    }
}
