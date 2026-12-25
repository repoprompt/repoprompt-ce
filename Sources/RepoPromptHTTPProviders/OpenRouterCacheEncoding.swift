import Foundation
import RepoPromptDomainRuntime

extension OpenRouterProvider {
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

    static func buildCacheableRequestBody(
        for message: AIMessage,
        modelName: String,
        maxTokens: Int?,
        temperature: Double?,
        stream: Bool
    ) throws -> Data {
        // Anthropic allows four explicit markers, including the system prompt.
        var remaining = 4
        func text(_ value: String, cache: Bool) -> ContentPart {
            guard cache, remaining > 0 else { return .text(value, cacheControl: nil) }
            remaining -= 1
            return .text(value, cacheControl: CacheControl())
        }

        var messages: [CacheableChatMessage] = []
        if !message.systemPrompt.isEmpty {
            messages.append(.init(role: "system", content: .parts([text(message.systemPrompt, cache: true)])))
        }
        for turn in try message.openAIChatTurns(embedSystemPrompt: false) {
            let role = turn.role == .user ? "user" : "assistant"
            if turn.blocks.isEmpty, turn.images.isEmpty, !turn.isPriorAssistant {
                messages.append(.init(role: role, content: .text(turn.body)))
                continue
            }
            var parts = turn.blocks.compactMap { block -> ContentPart? in
                guard !block.text.isEmpty else { return nil }
                return text(block.text, cache: block.isCacheBreakpoint)
            }
            if !turn.body.isEmpty {
                parts.append(text(turn.body, cache: turn.isPriorAssistant))
            }
            for image in turn.images {
                if let title = image.title { parts.append(.text(title, cacheControl: nil)) }
                parts.append(.imageURL(image.url.absoluteString))
            }
            messages.append(.init(role: role, content: parts.isEmpty ? .text("") : .parts(parts)))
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
}
