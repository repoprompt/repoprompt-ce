import Foundation
import MCP // for Value

struct ChatSendReply: Codable {
    let chatId: UUID
    let shortId: String
    let mode: String
    let response: String?
    let errors: [String]?
    let oracleGroup: ContextBuilderOracleGroupReply?
    /// Transient recovery actions for MCP presentation; excluded from persistence encoding.
    let actions: [Value]?

    enum CodingKeys: String, CodingKey {
        case chatId
        case shortId
        case mode
        case response
        case errors
        case oracleGroup
    }

    init(
        chatId: UUID,
        shortId: String,
        mode: String,
        response: String?,
        errors: [String]?,
        oracleGroup: ContextBuilderOracleGroupReply? = nil,
        actions: [Value]? = nil
    ) {
        self.chatId = chatId
        self.shortId = shortId
        self.mode = mode
        self.response = response
        self.errors = errors
        self.oracleGroup = oracleGroup
        self.actions = actions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chatId = try container.decode(UUID.self, forKey: .chatId)
        shortId = try container.decode(String.self, forKey: .shortId)
        mode = try container.decode(String.self, forKey: .mode)
        response = try container.decodeIfPresent(String.self, forKey: .response)
        errors = try container.decodeIfPresent([String].self, forKey: .errors)
        oracleGroup = try container.decodeIfPresent(ContextBuilderOracleGroupReply.self, forKey: .oracleGroup)
        actions = nil
    }

    func withActions(_ actions: [Value]?) -> ChatSendReply {
        ChatSendReply(
            chatId: chatId,
            shortId: shortId,
            mode: mode,
            response: response,
            errors: errors,
            oracleGroup: oracleGroup,
            actions: actions
        )
    }

    func toMCPValue(includeActions: Bool = true) -> Value {
        var obj: [String: Value] = [
            "chat_id": .string(shortId), // Only expose short ID
            "mode": .string(mode)
        ]
        if let r = response { obj["response"] = .string(r) }
        if let e = errors { obj["errors"] = .array(e.map { .string($0) }) }
        if let oracleGroup {
            obj.merge(oracleGroup.toMCPFields()) { _, groupValue in groupValue }
        }
        if includeActions, let actions, !actions.isEmpty {
            obj["actions"] = .array(actions)
        }

        return .object(obj)
    }
}
