import CryptoKit
import Foundation
import RepoPromptDomainRuntime
import SwiftOpenAI

/// Shared ordering and attachment plan for SDK chat and block-based OpenRouter requests.
struct OpenAIChatTurn {
    let role: ConversationEntry.Role
    let blocks: [PromptTailBlock]
    let body: String
    let images: [(title: String?, url: URL)]
    let isPriorAssistant: Bool

    var text: String {
        let context = blocks.map(\.text).joined(separator: "\n\n")
        guard !context.isEmpty else { return body }
        return body.isEmpty ? context : context + "\n" + body
    }

    var content: ChatCompletionParameters.Message.ContentType {
        guard !images.isEmpty else { return .text(text) }
        var parts: [ChatCompletionParameters.Message.ContentType.MessageContent] = []
        let combined = text
        if !combined.isEmpty { parts.append(.text(combined)) }
        for image in images {
            if let title = image.title { parts.append(.text(title)) }
            parts.append(.imageUrl(.init(url: image.url, detail: nil)))
        }
        return .contentArray(parts)
    }
}

extension RepoPromptDomainRuntime.AIMessage {
    /// Use only the stable prefix that actually starts Responses input. Stop after
    /// enough context, so an optional review diff does not reroute a large workspace.
    private func promptCacheKey(prefix: [PromptTailBlock]) -> String? {
        var hash = SHA256()
        var length = 0
        func append(_ text: String) {
            guard !text.isEmpty else { return }
            hash.update(data: Data(text.utf8.prefix(8192 - length)))
            hash.update(data: Data([0x1F]))
            length += min(8192 - length, text.utf8.count)
        }

        append(systemPrompt)
        if conversationMessages.first?.role == .user || (conversationMessages.isEmpty && attachments.isEmpty) {
            for block in prefix {
                append(block.text)
                if length >= 2048 { break }
            }
        }
        guard length >= 2048 else { return nil }
        return "rpce-v1-" + hash.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func openAIChatTurns(embedSystemPrompt: Bool) throws -> [OpenAIChatTurn] {
        let planned = try AttachmentEncoding.plan(attachments, route: .openAIChat)
        let tail = conversationTail(embedSystemPrompt: embedSystemPrompt)
        let first = conversationMessages.firstIndex { $0.role == .user }
        let last = conversationMessages.lastIndex { $0.role == .user }
        let images = try planned.compactMap { item -> (title: String?, url: URL)? in
            switch item.delivery {
            case let .nativeImage(mediaType, data):
                guard let url = URL(string: AttachmentEncoding.dataURL(mimeType: mediaType.rawValue, data: data)) else {
                    throw AttachmentEncodingInvariant.unencodable(fileName: item.attachment.fileName, route: .openAIChat)
                }
                return (item.titleAnnotation, url)
            case .inlineText:
                return nil
            case .nativeDocument:
                throw item.undeclaredRung(on: .openAIChat)
            }
        }

        var turns = conversationMessages.enumerated().map { index, entry in
            let current = index == last
            let blocks = (index == first ? tail.prefix : []) + (current ? tail.turn : [])
            let prior = entry.role == .assistant && first != last && index + 1 == last
            return OpenAIChatTurn(
                role: entry.role,
                blocks: blocks,
                body: current ? AttachmentEncoding.prependingInlineText(of: planned, to: entry.content) : entry.content,
                images: current ? images : [],
                isPriorAssistant: prior
            )
        }
        if last == nil, !planned.isEmpty || (turns.isEmpty && (!tail.prefix.isEmpty || !tail.turn.isEmpty)) {
            let blocks = tail.prefix + tail.turn
            // Inline files precede the context in this synthetic turn. A breakpoint
            // after a request-specific attachment would also cache the attachment.
            let inline = planned.contains { $0.inlineTextBlock != nil }
            let body = inline ? AttachmentEncoding.prependingInlineText(of: planned, to: blocks.map(\.text).joined(separator: "\n\n")) : ""
            turns.append(OpenAIChatTurn(role: .user, blocks: inline ? [] : blocks, body: body, images: images, isPriorAssistant: false))
        }
        return turns
    }

    package func openAIChatMessages(embedSystemPrompt: Bool) throws -> [ChatCompletionParameters.Message] {
        var messages: [ChatCompletionParameters.Message] = []
        if !embedSystemPrompt, !systemPrompt.isEmpty {
            messages.append(.init(role: .system, content: .text(systemPrompt)))
        }
        for turn in try openAIChatTurns(embedSystemPrompt: embedSystemPrompt) {
            messages.append(.init(role: turn.role == .user ? .user : .assistant, content: turn.content))
        }
        return messages
    }

    /// Generates the full array of `InputItem`s for the Responses-API,
    /// keeping the same workspace prefix and current-turn instructions as Chat.
    ///
    /// All assistant turns are encoded as normal `message` objects
    /// (role = "assistant").  This avoids the need for the `msg_…` ids that
    /// `output_message` objects require.
    package func openAIResponsesInput() throws -> SwiftOpenAI.InputType {
        try openAIResponsesPayload(includeCacheKey: false).input
    }

    func openAIResponsesPayload(includeCacheKey: Bool) throws -> (input: SwiftOpenAI.InputType, cacheKey: String?) {
        let planned = try AttachmentEncoding.plan(attachments, route: .openAIResponses)
        let tail = conversationTail()

        var items: [SwiftOpenAI.InputItem] = []
        var firstUser = true
        let lastUserIndex = conversationMessages.lastIndex { $0.role == .user }

        // 2. Walk through the stored conversation.
        for (index, entry) in conversationMessages.enumerated() {
            switch entry.role {
            case .user:
                var text = index == lastUserIndex
                    ? AttachmentEncoding.prependingInlineText(of: planned, to: entry.content)
                    : entry.content
                let blocks = (firstUser ? tail.prefix : []) + (index == lastUserIndex ? tail.turn : [])
                if !blocks.isEmpty {
                    text = blocks.map(\.text).joined(separator: "\n\n") + "\n\n" + text
                }
                firstUser = false

                let content = if index == lastUserIndex {
                    try openAIResponsesContent(text: text, planned: planned)
                } else {
                    SwiftOpenAI.MessageContent.text(text)
                }
                let msg = SwiftOpenAI.InputMessage(
                    role: "user",
                    content: content
                )
                items.append(.message(msg))

            case .assistant:
                // Previous assistant reply – send as a plain message.
                let msg = SwiftOpenAI.InputMessage(
                    role: "assistant",
                    content: .text(entry.content)
                )
                items.append(.message(msg))
            }
        }

        // 3. Edge-case: no user message yet. Preserve the text-only behavior of
        // adding context only when there are no existing conversation items.
        if lastUserIndex == nil, !planned.isEmpty || (items.isEmpty && (!tail.prefix.isEmpty || !tail.turn.isEmpty)) {
            let prompt = (tail.prefix + tail.turn).map(\.text).joined(separator: "\n\n")
            let text = AttachmentEncoding.prependingInlineText(of: planned, to: prompt)
            let msg = try SwiftOpenAI.InputMessage(
                role: "user",
                content: openAIResponsesContent(text: text, planned: planned)
            )
            items.append(.message(msg))
        }

        return (.array(items), includeCacheKey ? promptCacheKey(prefix: tail.prefix) : nil)
    }

    private func openAIResponsesContent(
        text: String,
        planned: [PlannedAttachment]
    ) throws -> SwiftOpenAI.MessageContent {
        var parts: [SwiftOpenAI.ContentItem] = []
        if !text.isEmpty {
            parts.append(.text(SwiftOpenAI.TextContent(text: text)))
        }
        var nativeCount = 0
        for item in planned {
            switch item.delivery {
            case let .nativeImage(mediaType, data):
                if let annotation = item.titleAnnotation {
                    parts.append(.text(SwiftOpenAI.TextContent(text: annotation)))
                }
                parts.append(.image(SwiftOpenAI.ImageContent(
                    detail: "auto",
                    imageUrl: AttachmentEncoding.dataURL(mimeType: mediaType.rawValue, data: data)
                )))
                nativeCount += 1
            case let .nativeDocument(data):
                if let annotation = item.titleAnnotation {
                    parts.append(.text(SwiftOpenAI.TextContent(text: annotation)))
                }
                parts.append(.file(SwiftOpenAI.FileContent(
                    fileData: AttachmentEncoding.dataURL(mimeType: "application/pdf", data: data),
                    filename: item.attachment.fileName
                )))
                nativeCount += 1
            case .inlineText:
                break
            }
        }
        return nativeCount == 0 ? .text(text) : .array(parts)
    }
}
