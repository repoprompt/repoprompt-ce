import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

struct MCPAgentOracleCapture {
    let arguments: [String: Value]
    let connectionID: UUID
    let mode: String
    let attachments: [OracleAttachmentRequest]
    let exportResponse: Bool
    let invocation: ToolInvocationContext
}

/// Agent-facing send contract shared by the physical and independent route adapters.
@MainActor
struct MCPAgentOracleTool<Context: Sendable, Caller> {
    let askOracleToolName = MCPWindowToolName.askOracle
    let capture: (MCPAgentOracleCapture) async throws -> (Context, OracleExportDestination?)
    let sendChat: @MainActor @Sendable ([String: Value], Context) async throws -> [String: Value]
    let unsupportedBackground: (String) -> Value
    let backgroundCaller: ([String: Value], ToolInvocationContext, String) async throws -> Caller?
    let admitsStart: (Caller) -> Bool
    let backgroundControl: ([String: Value], ToolInvocationContext, Bool) async throws -> Value
    let startBackground: ([String: Value], Context, Caller, UUID, MCPToolPublicationHandoff?) async throws -> Value
    let busyContinuation: (String, Caller) async -> Value?
    let busyAfterClaim: ([String: Value], Caller?) async -> Value?
    let sendStageProgress: (UUID?, String, String, String) async -> Void
    let withHeartbeat: (UUID?, String, String, String, @escaping MCPOracleToolService.ChatSendOperation) async throws -> [String: Value]
    let export: MCPOracleToolService.ExportOracleResponse

    func executeAskOracle(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        let operation = try OracleBackgroundContract.operation(args, read: false)
        if operation == "cancel" { return try await backgroundControl(args, invocationContext, true) }
        let background = try OracleBackgroundContract.boolean(args, "background", default: false)
        let backgroundCaller: Caller?
        if background {
            guard invocationContext.metadata.invocationID != nil,
                  let caller = try await self.backgroundCaller(args, invocationContext, askOracleToolName), admitsStart(caller)
            else { return unsupportedBackground("session") }
            backgroundCaller = caller
        } else { backgroundCaller = nil }
        var args = args
        args.removeValue(forKey: "op")
        args.removeValue(forKey: "background")
        try MCPOracleToolService.validateOracleArguments(toolName: MCPWindowToolName.askOracle, args: args)
        try MCPOracleToolService.validateCommonOracleArgs(args)
        let attachmentRequests = try OracleAttachmentContract.parseArguments(args)

        guard let connectionID = invocationContext.connectionID else {
            throw MCPError.invalidParams("ask_oracle requires an active MCP connection")
        }

        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try MCPOracleToolService.parseExportResponseFlag(args)
        if background && exportResponse { return unsupportedBackground("export") }
        let newChat = args["new_chat"]?.boolValue ?? false
        let chatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedChatID = (chatID?.isEmpty == false) ? chatID : nil
        let requestedModelOverride = try MCPOracleToolService.parseOracleModelOverride(args["model"])
        let additionalOracles = try OracleAdditionalOraclesContract.parseArguments(args)
        let route: OracleConversationRoute
        do {
            route = try OracleConversationRoute.resolve(
                chatID: normalizedChatID,
                newChat: newChat,
                modelOverride: requestedModelOverride,
                whenMissingChatID: .startNew,
                additionalOracles: additionalOracles
            )
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        let (isStartRoute, continuationChatID, modelOverride): (Bool, String?, String?) = switch route {
        case let .start(primaryModelOverride): (true, nil, primaryModelOverride)
        case let .continuation(chatID): (false, chatID, nil)
        case .implicitContinuation:
            throw MCPError.internalError("ask_oracle resolved an invalid implicit continuation route")
        }
        if let continuationChatID {
            let controlCaller: Caller? = if let backgroundCaller { backgroundCaller }
            else { try? await self.backgroundCaller(args, invocationContext, askOracleToolName) }
            if let caller = controlCaller, let busy = await busyContinuation(continuationChatID, caller) { return busy }
        }
        let (tabContext, exportDestination) = try await capture(.init(arguments: args, connectionID: connectionID, mode: modeRaw, attachments: attachmentRequests, exportResponse: exportResponse, invocation: invocationContext))

        var chatArgs: [String: Value] = [
            "message": .string(message),
            "mode": .string(modeRaw),
            "new_chat": .bool(isStartRoute)
        ]
        if let continuationChatID {
            chatArgs["chat_id"] = .string(continuationChatID)
        }
        if let modelOverride {
            chatArgs["model"] = .string(modelOverride)
        }
        if let additionalOracles {
            chatArgs[OracleAdditionalOraclesContract.argumentName] = .array(additionalOracles.map(Value.string))
        }

        if let backgroundCaller, let invocationID = invocationContext.metadata.invocationID {
            return try await startBackground(chatArgs, tabContext, backgroundCaller, invocationID, invocationContext.publicationHandoff)
        }

        await sendStageProgress(connectionID, askOracleToolName, "starting", "Starting Oracle...")

        let capturedChatArgs = chatArgs
        let capturedTabContext = tabContext
        var result: [String: Value]
        do {
            result = try await withHeartbeat(
                connectionID, askOracleToolName, "waiting", "Waiting for Oracle response..."
            ) { try await sendChat(capturedChatArgs, capturedTabContext) }
        } catch OracleGroupClaimError.conflict {
            let caller = try? await self.backgroundCaller(args, invocationContext, askOracleToolName)
            guard let busy = await busyAfterClaim(chatArgs, caller) else { throw OracleGroupClaimError.conflict }
            return busy
        }

        if exportResponse {
            let groupResult = try MCPOracleToolService.decodeOracleGroupResultForExport(result)
            if let groupResult, !groupResult.oracleResults.contains(where: { $0.status == .completed }) {
                result["oracle_export_error"] = .string("No Oracle completed with an answer to export.")
            } else {
                result = try await MCPOracleToolService.exportSettledOracleResponse(result, export: export, request: OracleExportRequest(
                    sourceTool: askOracleToolName,
                    mode: modeRaw,
                    message: message,
                    chatID: result["chat_id"]?.stringValue ?? continuationChatID,
                    response: result["response"]?.stringValue,
                    groupResult: groupResult,
                    reconciliationGuidance: result["oracle_reconciliation_guidance"]?.stringValue,
                    destination: exportDestination
                ))
            }
        }

        await sendStageProgress(connectionID, askOracleToolName, "complete", "Oracle complete")
        return .object(result)
    }
}
