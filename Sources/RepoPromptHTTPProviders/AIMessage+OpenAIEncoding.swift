import Foundation
import RepoPromptDomainRuntime
import SwiftOpenAI

package extension RepoPromptDomainRuntime.AIMessage {
    /// Generates the full array of `ChatCompletionParameters.Message` objects
    /// that an OpenAI‑style chat endpoint expects.
    ///
    /// Replaces the old `createMessages` helper (which has been removed from
    /// providers).
    func openAIChatMessages(embedSystemPrompt: Bool) throws -> [ChatCompletionParameters.Message] {
        let planned = try AttachmentEncoding.plan(attachments, route: .openAIChat)
        let tail = conversationTail(embedSystemPrompt: embedSystemPrompt)

        var msgs: [ChatCompletionParameters.Message] = []

        if !embedSystemPrompt, !systemPrompt.isEmpty {
            msgs.append(.init(role: .system, content: .text(systemPrompt)))
        }

        let firstUserIndex = conversationMessages.firstIndex { $0.role == .user }
        let lastUserIndex = conversationMessages.lastIndex { $0.role == .user }

        for (idx, entry) in conversationMessages.enumerated() {
            let role: ChatCompletionParameters.Message.Role = (entry.role == .user)
                ? .user
                : .assistant
            let isFirstUser = entry.role == .user && idx == firstUserIndex
            let isLastUser = entry.role == .user && idx == lastUserIndex
            var body = isLastUser
                ? AttachmentEncoding.prependingInlineText(of: planned, to: entry.content)
                : entry.content
            if isFirstUser || isLastUser {
                let blocks = (isFirstUser ? tail.prefix : []) + (isLastUser ? tail.turn : [])
                let prompt = blocks.map(\.text).joined(separator: "\n\n")
                if !prompt.isEmpty {
                    body = body.isEmpty ? prompt : prompt + "\n" + body
                }
            }
            if isLastUser {
                try msgs.append(.init(role: role, content: openAIChatContent(text: body, planned: planned)))
            } else {
                msgs.append(.init(role: role, content: .text(body)))
            }
        }

        if lastUserIndex == nil, !planned.isEmpty || (conversationMessages.isEmpty && (!tail.prefix.isEmpty || !tail.turn.isEmpty)) {
            let prompt = (tail.prefix + tail.turn).map(\.text).joined(separator: "\n\n")
            let text = AttachmentEncoding.prependingInlineText(of: planned, to: prompt)
            try msgs.append(.init(role: .user, content: openAIChatContent(text: text, planned: planned)))
        }

        return msgs
    }

    /// Generates the full array of `InputItem`s for the Responses-API,
    /// keeping the same workspace prefix and current-turn instructions as Chat.
    ///
    /// All assistant turns are encoded as normal `message` objects
    /// (role = "assistant").  This avoids the need for the `msg_…` ids that
    /// `output_message` objects require.
    func openAIResponsesInput() throws -> SwiftOpenAI.InputType {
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

        return .array(items)
    }

    private func openAIChatContent(
        text: String,
        planned: [PlannedAttachment]
    ) throws -> ChatCompletionParameters.Message.ContentType {
        var parts: [ChatCompletionParameters.Message.ContentType.MessageContent] = []
        if !text.isEmpty {
            parts.append(.text(text))
        }
        var nativeCount = 0
        for item in planned {
            switch item.delivery {
            case let .nativeImage(mediaType, data):
                guard let imageURL = URL(string: AttachmentEncoding.dataURL(mimeType: mediaType.rawValue, data: data)) else {
                    throw AttachmentEncodingInvariant.unencodable(fileName: item.attachment.fileName, route: .openAIChat)
                }
                if let annotation = item.titleAnnotation {
                    parts.append(.text(annotation))
                }
                parts.append(.imageUrl(.init(url: imageURL, detail: nil)))
                nativeCount += 1
            case .inlineText:
                break
            case .nativeDocument:
                throw item.undeclaredRung(on: .openAIChat)
            }
        }
        return nativeCount == 0 ? .text(text) : .contentArray(parts)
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
