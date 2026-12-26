import Foundation
import MCP
import RepoPromptDomainRuntime

struct MCPContextBuilderRequest {
    let instructions: String
    let responseType: ContextBuilderResponseType?
    let oraclePreset: String?
    let exportResponse: Bool

    nonisolated init(_ args: [String: Value]) throws {
        guard args["page"] == nil else {
            throw MCPError.invalidParams("page is only supported on oracle_chat_log.")
        }
        guard args["context_pack_ref"] == nil else {
            throw MCPError.invalidParams(
                "context_pack_ref is accepted only by the direct-headless Context Builder adapter."
            )
        }
        instructions = args["instructions"]?.stringValue ?? ""
        responseType = try ContextBuilderResponseType.parse(from: args["response_type"])
        oraclePreset = try Self.parseOraclePreset(args["oracle_preset"], responseType: responseType)
        if let value = args["export_response"] {
            guard let boolValue = value.boolValue else {
                throw MCPError.invalidParams("export_response must be a boolean")
            }
            if boolValue, responseType?.wantsResponse != true {
                throw MCPError.invalidParams("export_response requires a response_type that generates a response (plan, question, or review).")
            }
            exportResponse = boolValue
        } else {
            exportResponse = false
        }
    }

    nonisolated static func parseOraclePreset(
        _ value: Value?,
        responseType: ContextBuilderResponseType?
    ) throws -> String? {
        guard let value else { return nil }
        guard let stringValue = value.stringValue else {
            throw MCPError.invalidParams("oracle_preset must be a string")
        }
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPError.invalidParams("oracle_preset cannot be blank")
        }
        guard trimmed.count <= OracleRosterContract.maximumModelIdentifierLength else {
            throw MCPError.invalidParams(
                "oracle_preset cannot exceed \(OracleRosterContract.maximumModelIdentifierLength) characters"
            )
        }
        guard responseType?.wantsResponse == true else {
            throw MCPError.invalidParams(
                "oracle_preset requires response_type plan, question, or review."
            )
        }
        return trimmed
    }
}

struct ContextBuilderToolResult: Codable {
    let tabID: String
    let status: String
    let prompt: String
    let fileCount: Int
    let totalTokens: Int?
    let userTotalTokens: Int?
    let tokenNote: String?
    let tokenBudget: Int?
    let promptMode: String?
    let agent: String?
    let model: String?
    let planningModel: String?
    let selection: String

    let responseType: String?
    let plan: ChatSendReply?
    let review: ChatSendReply?
    let followUpHint: String?
    let oracleExportPath: String?
    let oracleExportInstruction: String?

    enum CodingKeys: String, CodingKey {
        case tabID = "context_id"
        case status, prompt
        case fileCount = "file_count"
        case totalTokens = "total_tokens"
        case userTotalTokens = "user_total_tokens"
        case tokenNote = "token_note"
        case tokenBudget = "token_budget"
        case promptMode = "prompt_mode"
        case agent, model
        case planningModel = "planning_model"
        case selection
        case responseType = "response_type"
        case plan
        case review
        case followUpHint = "follow_up_hint"
        case oracleExportPath = "oracle_export_path"
        case oracleExportInstruction = "oracle_export_instruction"
    }

    func toMCPValue() -> Value {
        var obj: [String: Value] = [
            "context_id": .string(tabID),
            "status": .string(status),
            "prompt": .string(prompt),
            "file_count": .int(fileCount),
            "selection": .string(selection)
        ]

        obj["total_tokens"] = totalTokens.map(Value.int)
        if let userTotalTokens {
            obj["user_total_tokens"] = .int(userTotalTokens)
        }
        if let tokenNote {
            obj["token_note"] = .string(tokenNote)
        }
        if let tokenBudget {
            obj["token_budget"] = .int(tokenBudget)
        }
        if let promptMode {
            obj["prompt_mode"] = .string(promptMode)
        }
        if let agent {
            obj["agent"] = .string(agent)
        }
        if let model {
            obj["model"] = .string(model)
        }
        if let planningModel {
            obj["planning_model"] = .string(planningModel)
        }
        if let responseType {
            obj["response_type"] = .string(responseType)
        }
        var liftedActions: [Value] = []
        if let plan {
            obj["plan"] = plan.toMCPValue(includeActions: false)
            if let actions = plan.actions {
                liftedActions.append(contentsOf: actions)
            }
        }
        if let review {
            obj["review"] = review.toMCPValue(includeActions: false)
            if let actions = review.actions {
                liftedActions.append(contentsOf: actions)
            }
        }
        if !liftedActions.isEmpty {
            obj["actions"] = .array(liftedActions)
        }
        if let hint = followUpHint {
            obj["follow_up_hint"] = .string(hint)
        }
        if let oracleExportPath {
            obj["oracle_export_path"] = .string(oracleExportPath)
        }
        if let oracleExportInstruction {
            obj["oracle_export_instruction"] = .string(oracleExportInstruction)
        }

        return .object(obj)
    }
}
