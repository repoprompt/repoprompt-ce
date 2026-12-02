import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

@MainActor
struct MCPOracleToolService {
    typealias RequestMetadata = MCPRequestMetadata
    typealias ResolvedTabContextSnapshot = MCPResolvedTabContextSnapshot
    typealias TabContextSnapshot = MCPTabContextSnapshot
    typealias ChatSendOperation = @Sendable () async throws -> [String: Value]
    typealias SendChat = @MainActor @Sendable (
        _ args: [String: Value],
        _ promptVM: PromptViewModel,
        _ tabContext: OracleViewModel.OracleSendTabContext?
    ) async throws -> [String: Value]
    typealias ExportOracleResponse = @MainActor @Sendable (OracleExportRequest) async throws -> OracleExportFile
    typealias StabilizedVirtualContext = @MainActor @Sendable (
        _ context: TabContextSnapshot
    ) async -> TabContextSnapshot
    typealias ResolveDelegatedReviewPackaging = @MainActor @Sendable (
        _ conversationTabID: UUID,
        _ conversationWorkspaceID: UUID?,
        _ conversationAgentSessionID: UUID?,
        _ conversationAgentRunID: UUID?
    ) async throws -> OracleViewModel.OracleSendPackagingContext?

    let askOracleToolName: String
    let oracleSendToolName: String
    let oracleChatLogToolName: String
    let promptVM: PromptViewModel
    let oracleVM: OracleViewModel
    let liveRunPurpose: MCPAppPhysicalCapabilityAdapters.LiveRunPurpose
    let resolveTabContextSnapshot: (RequestMetadata) throws -> ResolvedTabContextSnapshot
    let requireCurrentTabContext: (String) async throws -> TabContextSnapshot
    let stabilizedVirtualContext: StabilizedVirtualContext
    let resolveDelegatedReviewPackaging: ResolveDelegatedReviewPackaging
    let rebindChatSessionIfNeeded: (_ metadata: RequestMetadata, _ chatIDString: String) throws -> Void
    let resolveTabIDForAgentMode: (_ args: [String: Value], _ connectionID: UUID?) async throws -> UUID
    let requireTargetWindow: () throws -> WindowState
    let rawExplicitTabID: (_ args: [String: Value]) -> String?
    let sendStageProgress: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String) async -> Void
    let withHeartbeat: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String, _ operation: @escaping ChatSendOperation) async throws -> [String: Value]
    let sendChat: SendChat
    let exportOracleResponse: ExportOracleResponse

    func executeOracleUtils(args: [String: Value]) async throws -> Value {
        let op = (args["op"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !op.isEmpty else {
            throw MCPError.invalidParams("oracle_utils requires an 'op' parameter.")
        }
        var forwarded = args
        forwarded.removeValue(forKey: "op")

        switch op {
        case "models":
            return try await executeOracleModelsUtility()
        case "sessions":
            return try await executeLiveOracleSessions(args: forwarded)
        default:
            throw MCPError.invalidParams("Unsupported oracle_utils op '\(op)'. Use models or sessions.")
        }
    }

    func executeOracleChatLog(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        let operation = try OracleBackgroundContract.operation(args, read: true)
        if operation == "collect" { return try await executeBackgroundOracleControl(args: args, invocation: invocationContext, cancel: false) }
        var args = args
        args.removeValue(forKey: "op")
        guard let connectionID = invocationContext.connectionID else {
            throw MCPError.invalidParams("oracle_chat_log requires an active MCP connection")
        }

        let allowedArgs: Set = ["chat_id", "limit", "include_user"]
        let unsupported = args.keys
            .filter { !$0.hasPrefix("_") && !allowedArgs.contains($0) }
            .sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "oracle_chat_log only accepts: chat_id, limit, include_user. Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }

        if let limitValue = args["limit"], limitValue.intValue == nil {
            throw MCPError.invalidParams("limit must be an integer")
        }
        if let includeUserValue = args["include_user"], includeUserValue.boolValue == nil {
            throw MCPError.invalidParams("include_user must be a boolean")
        }
        if let chatIDRaw = args["chat_id"]?.stringValue,
           chatIDRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            throw MCPError.invalidParams("chat_id cannot be empty when provided")
        }

        let hasExplicitTabID = rawExplicitTabID(args) != nil
        let tabID: UUID
        let tabContext: TabContextSnapshot?
        if hasExplicitTabID {
            tabID = try await resolveTabIDForAgentMode(args, connectionID)
            let requestContext = try? await requireCurrentTabContext(oracleChatLogToolName)
            tabContext = (requestContext?.tabID == tabID) ? requestContext : nil
        } else {
            let currentContext = try await requireCurrentTabContext(oracleChatLogToolName)
            tabID = currentContext.tabID
            tabContext = currentContext
        }
        let targetWindow = try requireTargetWindow()
        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: tabContext)

        let result = try await oracleVM.tool_oracleChatLog(
            args: args,
            tabID: tabID,
            agentModeSessionID: owner.agentSessionID,
            agentModeRunID: owner.runID
        )
        return .object(result)
    }

    // MARK: - ask_oracle (agent-mode only)

    func executeAskOracle(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        let operation = try OracleBackgroundContract.operation(args, read: false)
        if operation == "cancel" { return try await executeBackgroundOracleControl(args: args, invocation: invocationContext, cancel: true) }
        let background = try OracleBackgroundContract.boolean(args, "background", default: false)
        let backgroundCaller: OracleBackgroundCaller?
        if background {
            guard invocationContext.metadata.invocationID != nil,
                  let caller = try await self.backgroundCaller(args: args, invocation: invocationContext, tool: askOracleToolName), caller.admitsStart
            else { return Self.backgroundEnvelope(.unsupported, reason: "session") }
            backgroundCaller = caller
        } else { backgroundCaller = nil }
        var args = args
        args.removeValue(forKey: "op")
        args.removeValue(forKey: "background")
        try Self.validateOracleArguments(toolName: MCPWindowToolName.askOracle, args: args)
        try validateCommonOracleArgs(args)
        let attachmentRequests = try OracleAttachmentContract.parseArguments(args)

        guard let connectionID = invocationContext.connectionID else {
            throw MCPError.invalidParams("ask_oracle requires an active MCP connection")
        }

        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try parseExportResponseFlag(args)
        if background && exportResponse { return Self.backgroundEnvelope(.unsupported, reason: "export") }
        let newChat = args["new_chat"]?.boolValue ?? false
        let chatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedChatID = (chatID?.isEmpty == false) ? chatID : nil
        let requestedModelOverride = try parseOracleModelOverride(args["model"])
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
        let targetWindow = try requireTargetWindow()

        let tabID = try await resolveTabIDForAgentMode(args, connectionID)
        let requestContext = try? await requireCurrentTabContext(askOracleToolName)
        let virtualContext = (requestContext?.tabID == tabID) ? requestContext : nil
        if let continuationChatID {
            guard let session = oracleVM.resolveSession(id: continuationChatID) else {
                throw MCPError.invalidParams("Chat with ID '\(continuationChatID)' not found")
            }
            guard let sessionTabID = session.composeTabID else {
                throw MCPError.invalidParams(
                    "Chat with ID '\(continuationChatID)' is not bound to a compose tab. Use a chat_id from the current tab."
                )
            }
            guard sessionTabID == tabID else {
                throw MCPError.invalidParams(
                    "Chat with ID '\(continuationChatID)' belongs to a different tab. ask_oracle can only continue chats from the current tab."
                )
            }
        }

        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: virtualContext)
        if let continuationChatID {
            let controlCaller: OracleBackgroundCaller? = if let backgroundCaller { backgroundCaller }
            else { try? await self.backgroundCaller(args: args, invocation: invocationContext, tool: askOracleToolName) }
            if let caller = controlCaller, let busy = await backgroundBusyContinuation(chatID: continuationChatID, caller: caller) { return busy }
        }
        var tabContext: OracleViewModel.OracleSendTabContext
        if let virtualContext, virtualContext.tabID == tabID {
            tabContext = try await oracleSendTabContext(
                from: virtualContext,
                owner: owner,
                origin: .askOracle,
                mode: modeRaw,
                attachmentRequests: attachmentRequests
            )
        } else {
            guard let tabSnapshot = targetWindow.workspaceManager.composeTabSnapshot(for: tabID) else {
                throw MCPError.internalError("Unable to resolve compose tab context for ask_oracle")
            }
            let lookupContext = try await oraclePackagingLookupContext(owner: owner)
            let attachments = try await loadOracleImages(
                attachmentRequests,
                lookupContext: lookupContext,
                sessionAttachmentPaths: sessionAttachmentPaths(
                    for: attachmentRequests,
                    tabID: tabID,
                    owner: owner
                )
            )
            let reviewGitContext = await promptVM.freezePromptGitReviewContext(
                workspaceID: targetWindow.workspaceManager.activeWorkspace?.id,
                tabID: tabID,
                sessionID: owner.agentSessionID,
                bindings: owner.worktreeBindingState.bindings ?? [],
                base: "HEAD"
            )
            let workspaceID = targetWindow.workspaceManager.activeWorkspace?.id
            let directPackaging = OracleViewModel.OracleSendPackagingContext(
                sourceTabID: tabID,
                sourceWorkspaceID: workspaceID,
                sourceSelectionRevision: workspaceID.map {
                    targetWindow.workspaceManager.selectionRevisionForMCP(
                        workspaceID: $0,
                        tabID: tabID
                    )
                } ?? 0,
                sourceAgentSessionID: owner.agentSessionID,
                sourceAgentRunID: owner.runID,
                promptText: tabSnapshot.promptText,
                selection: tabSnapshot.selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                provenance: .direct
            )
            let packaging = try await reviewPackaging(
                mode: modeRaw,
                conversationTabID: tabID,
                conversationWorkspaceID: workspaceID,
                owner: owner,
                direct: directPackaging
            )
            tabContext = OracleViewModel.OracleSendTabContext(
                tabID: tabID,
                workspaceID: workspaceID,
                origin: .askOracle,
                agentModeSessionID: owner.agentSessionID,
                agentModeRunID: owner.runID,
                packaging: packaging,
                attachments: attachments
            )
        }

        if let invocationID = invocationContext.metadata.invocationID {
            tabContext.toolSettlement = targetWindow.agentModeViewModel.oracleToolSettlementCallbacks(tabID: tabID, sessionID: owner.agentSessionID, runID: owner.runID, invocationID: invocationID, toolName: askOracleToolName)
        }

        let exportDestination: OracleExportDestination? = if exportResponse {
            try MCPServerViewModel.makeOracleExportDestination(
                workspace: targetWindow.workspaceManager.activeWorkspace,
                windowID: targetWindow.windowID,
                tabID: tabID,
                lookupContext: tabContext.packaging.lookupContext ?? .visibleWorkspace
            )
        } else {
            nil
        }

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
            return try await startBackgroundOracle(args: chatArgs, tabContext: tabContext, caller: backgroundCaller, invocationID: invocationID)
        }

        await sendStageProgress(connectionID, askOracleToolName, "starting", "Starting Oracle...")

        let capturedChatArgs = chatArgs
        let capturedTabContext = tabContext
        var result: [String: Value]
        do {
            result = try await withHeartbeat(
                connectionID, askOracleToolName, "waiting", "Waiting for Oracle response..."
            ) { try await sendChat(capturedChatArgs, promptVM, capturedTabContext) }
        } catch OracleGroupClaimError.conflict {
            let caller = try? await self.backgroundCaller(args: args, invocation: invocationContext, tool: askOracleToolName)
            guard let busy = await backgroundBusyAfterClaim(args: chatArgs, caller: caller) else { throw OracleGroupClaimError.conflict }
            return busy
        }

        if exportResponse {
            let groupResult = try Self.decodeOracleGroupResultForExport(result)
            result = try await exportSettledOracleResponse(result, request: OracleExportRequest(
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

        await sendStageProgress(connectionID, askOracleToolName, "complete", "Oracle complete")
        return .object(result)
    }

    // MARK: - oracle_send

    func executeOracleSend(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        try Self.validateOracleArguments(toolName: MCPWindowToolName.oracleSend, args: args)
        try validateCommonOracleArgs(args)
        let attachmentRequests = try OracleAttachmentContract.parseArguments(args)
        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try parseExportResponseFlag(args)
        let newChat = args["new_chat"]?.boolValue ?? false
        let chatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedChatID = (chatID?.isEmpty == false) ? chatID : nil
        let requestedModelOverride = try parseOracleModelOverride(args["model"])
        let additionalOracles = try OracleAdditionalOraclesContract.parseArguments(args)
        let route: OracleConversationRoute
        do {
            route = try OracleConversationRoute.resolve(
                chatID: normalizedChatID,
                newChat: newChat,
                modelOverride: requestedModelOverride,
                whenMissingChatID: .continueCurrent,
                additionalOracles: additionalOracles
            )
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
        let continuationChatID: String? = switch route {
        case .start, .implicitContinuation: nil
        case let .continuation(chatID): chatID
        }

        let connectionID = invocationContext.connectionID
        let runPurpose: MCPRunPurpose = if let connectionID {
            await liveRunPurpose(connectionID)
        } else {
            .unknown
        }
        let targetWindow: WindowState? = if exportResponse || runPurpose == .agentModeRun {
            try requireTargetWindow()
        } else {
            nil
        }
        let metadata = invocationContext.metadata
        let resolvedContext = try resolveTabContextSnapshot(metadata)
        var tabContext: OracleViewModel.OracleSendTabContext? = nil

        if runPurpose != .agentModeRun, let continuationChatID {
            try rebindChatSessionIfNeeded(metadata, continuationChatID)
        }

        let context = try await requireCurrentTabContext(oracleSendToolName)
        if runPurpose == .agentModeRun, let targetWindow {
            let owner = await resolveAgentOracleOwner(tabID: context.tabID, targetWindow: targetWindow, tabContext: context)
            tabContext = try await oracleSendTabContext(
                from: context,
                owner: owner,
                origin: .oracleSend,
                mode: modeRaw,
                attachmentRequests: attachmentRequests
            )
        } else {
            tabContext = try await oracleSendTabContext(
                from: context,
                origin: .oracleSend,
                mode: modeRaw,
                attachmentRequests: attachmentRequests
            )
        }

        if runPurpose == .agentModeRun, let targetWindow, let invocationID = metadata.invocationID {
            let settlement = targetWindow.agentModeViewModel.oracleToolSettlementCallbacks(tabID: context.tabID, sessionID: tabContext?.agentModeSessionID, runID: tabContext?.agentModeRunID, invocationID: invocationID, toolName: oracleSendToolName)
            tabContext?.toolSettlement = settlement
        }

        let exportDestination: OracleExportDestination? = if exportResponse, let targetWindow {
            try MCPServerViewModel.makeOracleExportDestination(
                workspace: targetWindow.workspaceManager.activeWorkspace,
                windowID: targetWindow.windowID,
                tabID: tabContext?.tabID,
                lookupContext: tabContext?.packaging.lookupContext ?? .visibleWorkspace
            )
        } else {
            nil
        }

        await sendStageProgress(connectionID, oracleSendToolName, "starting", "Starting Oracle...")

        var chatArgs = args
        chatArgs.removeValue(forKey: "export_response")
        for key in OracleAttachmentContract.redactedArgumentKeys {
            chatArgs.removeValue(forKey: key)
        }

        let capturedTabContext = tabContext
        let capturedChatArgs = chatArgs
        var result: [String: Value]
        do {
            result = try await withHeartbeat(
                connectionID, oracleSendToolName, "waiting", "Waiting for Oracle response..."
            ) { try await sendChat(capturedChatArgs, promptVM, capturedTabContext) }
        } catch OracleGroupClaimError.conflict {
            let caller = try? await backgroundCaller(args: args, invocation: invocationContext, tool: oracleSendToolName)
            guard let busy = await backgroundBusyAfterClaim(args: chatArgs, caller: caller) else { throw OracleGroupClaimError.conflict }
            return busy
        }

        if exportResponse {
            let groupResult = try Self.decodeOracleGroupResultForExport(result)
            let normalizedChatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            result = try await exportSettledOracleResponse(result, request: OracleExportRequest(
                sourceTool: oracleSendToolName,
                mode: modeRaw,
                message: message,
                chatID: result["chat_id"]?.stringValue ?? ((normalizedChatID?.isEmpty == false) ? normalizedChatID : nil),
                response: result["response"]?.stringValue,
                groupResult: groupResult,
                reconciliationGuidance: result["oracle_reconciliation_guidance"]?.stringValue,
                destination: exportDestination
            ))
        }

        await sendStageProgress(connectionID, oracleSendToolName, "complete", "Oracle complete")
        return .object(result)
    }

    // MARK: - Shared helpers

    /// Optional export failures must not discard an already-settled Oracle response.
    /// Non-group cancellation retains its request-owned cancellation contract.
    func exportSettledOracleResponse(
        _ reply: [String: Value], request: OracleExportRequest
    ) async throws -> [String: Value] {
        var result = reply
        let cancellationNotice = Value.string(
            "Oracle export cancelled; output may remain. Recover the settled result using the returned lane chat IDs."
        )
        if Task.isCancelled, request.groupResult != nil {
            result["oracle_export_error"] = cancellationNotice
            return result
        }
        do {
            let export = try await exportOracleResponse(request)
            result["oracle_export_path"] = .string(export.path)
            result["oracle_export_instruction"] = .string(export.instruction)
        } catch is CancellationError {
            guard request.groupResult != nil else { throw CancellationError() }
            result["oracle_export_error"] = cancellationNotice
        } catch {
            // Export may have written output before failing. Keep response truth and
            // recovery handles without exposing arbitrary exporter error details.
            result["oracle_export_error"] = .string(
                "Oracle export failed; output may remain. Recover the settled result using the returned chat IDs."
            )
        }
        return result
    }

    static func decodeOracleGroupResultForExport(_ result: [String: Value]) throws -> OracleGroupResult? {
        guard result["oracle_group_id"] != nil else { return nil }
        do {
            let data = try JSONEncoder().encode(result)
            return try JSONDecoder().decode(OracleGroupResult.self, from: data)
        } catch {
            throw MCPError.internalError(
                "Oracle returned an invalid grouped result for export: \(error.localizedDescription)"
            )
        }
    }

    private func parseExportResponseFlag(_ args: [String: Value]) throws -> Bool {
        guard let value = args["export_response"] else { return false }
        guard let boolValue = value.boolValue else {
            throw MCPError.invalidParams("export_response must be a boolean")
        }
        return boolValue
    }

    private static let oracleArgumentNames = [
        "message", "mode", "chat_id", "new_chat", "model", OracleAdditionalOraclesContract.argumentName, OracleAttachmentContract.argumentName, "export_response"
    ]

    /// The deprecated `images` alias is accepted but deliberately not listed, so the error steers
    /// callers to `attachments`.
    private static let acceptedOracleArgumentNames = Set(oracleArgumentNames + [
        OracleAttachmentContract.legacyImagesArgumentName
    ])

    private static func validateOracleArguments(toolName: String, args: [String: Value]) throws {
        let unsupported = args.keys
            .filter { !$0.hasPrefix("_") && !acceptedOracleArgumentNames.contains($0) }
            .sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "\(toolName) only accepts: \(oracleArgumentNames.joined(separator: ", ")). Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }
    }

    private func parseOracleModelOverride(_ value: Value?) throws -> String? {
        guard let value else { return nil }
        guard case let .string(raw) = value else {
            throw MCPError.invalidParams("model must be a string")
        }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              normalized.count <= OracleRosterContract.maximumModelIdentifierLength
        else {
            throw MCPError.invalidParams(
                "model must be non-empty and at most \(OracleRosterContract.maximumModelIdentifierLength) characters"
            )
        }
        return normalized
    }

    private func validateCommonOracleArgs(_ args: [String: Value]) throws {
        let message = (args["message"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            throw MCPError.invalidParams("message cannot be empty")
        }

        let modeRaw = args["mode"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "chat"
        guard ["chat", "plan", "review"].contains(modeRaw) else {
            throw MCPError.invalidParams("Invalid mode: \(modeRaw). Valid modes: chat, plan, review")
        }

        if let chatIDValue = args["chat_id"] {
            guard let chatIDRaw = chatIDValue.stringValue else {
                throw MCPError.invalidParams("chat_id must be a string")
            }
            guard !chatIDRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPError.invalidParams("chat_id cannot be empty when provided")
            }
        }
        if let newChatValue = args["new_chat"], newChatValue.boolValue == nil {
            throw MCPError.invalidParams("new_chat must be a boolean")
        }
    }

    private func oracleModelAvailabilityGuidance(for model: AIModel) -> String {
        switch model.providerType {
        case .claudeCode:
            if let descriptor = ClaudeCodeAIModelCatalog.compatibleBackendDescriptor(for: model) {
                return "Configure and enable \(descriptor.groupDisplayName) in Settings."
            }
            return "Connect Claude Code in Settings."
        case .antigravity:
            return "Sign in with agy and test Google Antigravity in Settings → CLI Providers."
        default:
            return "Please check that the \(model.providerType.displayName) API key is configured in Settings."
        }
    }

    private func executeOracleModelsUtility() async throws -> Value {
        try await promptVM.apiSettingsViewModel?.awaitInitialCLIAvailability()
        let window = try requireTargetWindow()
        let primaryLabel = OracleRosterContract.displayLabel(laneIndex: 0)
        let settingsStore = GlobalSettingsStore.shared
        let exposesPresets = settingsStore.mcpShowModelPresets()
            && !settingsStore.mcpTemporarilyDisablePresets()
        let presets = exposesPresets ? ModelPresetsManager.shared.allPresets() : []
        var lines: [String] = []
        if presets.isEmpty {
            do {
                let model = try defaultCurrentChatModelInfo()
                lines.append("Available models:\n- \(model.id): \(model.name) — modes: [Chat, Plan, Review] — \(model.description ?? "MCP Oracle Model")")
            } catch {
                lines.append("- \(primaryLabel): \(error.localizedDescription)")
            }
        } else {
            lines.append("Available Model Presets (automatic-selection priority order):")
        }
        let chatPresets = ChatPresetManager.shared.allPresets
        for (priority, preset) in presets.enumerated() {
            lines.append("- \(priority + 1). \(preset.name) (\(preset.id.uuidString))")
            for (laneIndex, rawModel) in preset.modelStrings.enumerated() {
                let label = OracleRosterContract.displayLabel(laneIndex: laneIndex)
                if let model = AIModel.fromModelName(rawModel) {
                    let availability = promptVM.mcpOracleIsProviderConfigured(for: model)
                        ? "available"
                        : "unavailable"
                    lines.append("  - \(label): \(model.displayName) (\(rawModel)) — \(availability)")
                } else {
                    lines.append("  - \(label): \(rawModel) — unknown model")
                }
            }
            var modes: [String] = []
            if preset.supports(mode: "chat") { modes.append("Chat") }
            if preset.supports(mode: "plan") { modes.append("Plan") }
            if preset.supports(mode: "review") { modes.append("Review") }
            lines.append("  - Modes: [\(modes.joined(separator: ", "))]")

            let mappings: [String] = [("Chat", "chat"), ("Plan", "plan"), ("Review", "review")].compactMap { label, mode in
                guard let id = preset.chatPresetMappings?.presetID(for: mode) else { return nil }
                let name = chatPresets.first(where: { $0.id == id })?.name ?? "Missing (\(id.uuidString))"
                return "\(label) → \(name)"
            }
            if !mappings.isEmpty {
                lines.append("  - Chat Presets: \(mappings.joined(separator: "; "))")
            }
            if let description = preset.description, !description.isEmpty {
                lines.append("  - \(description)")
            }
        }
        let workspaceID = window.workspaceManager.activeWorkspace?.id
        let profile = settingsStore.effectiveAgentModelsProfile(workspaceID: workspaceID)
        lines.append("Configured Oracle settings roster (not Model Presets):")
        if profile.planningModelRaw == nil {
            lines.append("- \(primaryLabel): not configured")
        }
        let roster: [(Int, String)] = profile.planningModelRaw.map { [(0, $0)] } ?? []
        for (laneIndex, identifier) in roster + profile.additionalOracleModelRaws.enumerated().map({ ($0.offset + 1, $0.element) }) {
            let availability = AIModel.fromModelName(identifier).map {
                promptVM.mcpOracleIsProviderConfigured(for: $0) ? "available" : "unavailable"
            } ?? "unknown model"
            lines.append("- \(OracleRosterContract.displayLabel(laneIndex: laneIndex)): \(identifier) — \(availability)")
        }
        return .string(lines.joined(separator: "\n"))
    }

    private func defaultCurrentChatModelInfo() throws -> ToolResultDTOs.ModelInfo {
        let resolution = promptVM.mcpOraclePlanningModelResolution()
        guard case let .configured(effectiveModel) = resolution else {
            let message = PromptViewModel.mcpOraclePlanningModelErrorMessage(
                for: resolution,
                availabilityGuidance: { model in oracleModelAvailabilityGuidance(for: model) }
            ) ?? "MCP Oracle model is not configured."
            throw MCPError.invalidParams(message)
        }
        return ToolResultDTOs.ModelInfo(
            id: "current_chat_model",
            name: effectiveModel.displayName,
            description: "MCP Oracle Model",
            supportedModes: ToolResultDTOs.SupportedModesInfo(chat: true, plan: true, review: true)
        )
    }

    private func executeLiveOracleSessions(args: [String: Value]) async throws -> Value {
        let allowedArgs: Set = ["limit", "scope", "context_id"]
        let unsupported = args.keys.filter { !$0.hasPrefix("_") && !allowedArgs.contains($0) }.sorted()
        if !unsupported.isEmpty {
            throw MCPError.invalidParams(
                "oracle_utils op='sessions' only accepts limit, scope, and context_id. Unsupported args: \(unsupported.joined(separator: ", "))"
            )
        }
        if let limitValue = args["limit"], limitValue.intValue == nil {
            throw MCPError.invalidParams("limit must be an integer")
        }
        if let contextIDValue = args["context_id"]?.stringValue {
            let trimmed = contextIDValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw MCPError.invalidParams("context_id cannot be empty when provided")
            }
            if UUID(uuidString: trimmed) == nil {
                throw MCPError.invalidParams("context_id must be a valid UUID. Use bind_context op=list to discover context_id values.")
            }
        }
        var listArgs: [String: Value] = [:]
        if let limit = args["limit"] {
            listArgs["limit"] = limit
        }
        if let scope = args["scope"] {
            listArgs["scope"] = scope
        }
        if let contextID = args["context_id"] {
            listArgs["tab_id"] = contextID
        }
        var result = try await oracleVM.tool_chatList(args: listArgs)
        result["action"] = .string("list")
        return .object(result)
    }

    private struct AgentOracleOwner {
        let agentSessionID: UUID?
        let runID: UUID?
        let worktreeBindingState: AgentSessionWorktreeBindingState
    }

    private func resolveAgentOracleOwner(
        tabID: UUID,
        targetWindow: WindowState,
        tabContext: TabContextSnapshot?
    ) async -> AgentOracleOwner {
        let agentModeViewModel = targetWindow.agentModeViewModel
        let storedSessionID = tabContext?.activeAgentSessionID
            ?? targetWindow.workspaceManager.composeTab(with: tabID)?.activeAgentSessionID
            ?? agentModeViewModel.session(for: tabID, createIfNeeded: false)?.activeAgentSessionID
        guard let storedSessionID else {
            return AgentOracleOwner(
                agentSessionID: nil,
                runID: tabContext?.runID,
                worktreeBindingState: .notApplicable
            )
        }

        let hydratedSession = await agentModeViewModel.ensureSessionReady(tabID: tabID)
        guard hydratedSession.activeAgentSessionID == storedSessionID else {
            return AgentOracleOwner(
                agentSessionID: storedSessionID,
                runID: tabContext?.runID ?? hydratedSession.runID,
                worktreeBindingState: .unavailable
            )
        }
        return AgentOracleOwner(
            agentSessionID: storedSessionID,
            runID: tabContext?.runID ?? hydratedSession.runID,
            worktreeBindingState: agentModeViewModel.worktreeBindingState(
                forAgentSessionID: storedSessionID,
                tabID: tabID
            )
        )
    }

    private func oraclePackagingLookupContext(for context: TabContextSnapshot) async throws -> WorkspaceLookupContext {
        if let authority = context.frozenFileToolAuthority {
            let targetWindow = try requireTargetWindow()
            try await authority.validate(
                workspaceManager: targetWindow.workspaceManager,
                store: targetWindow.promptManager.workspaceFileContextStore
            )
            return authority.lookupContext
        }
        return try await requiredOracleLookupContext(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: context.activeAgentSessionID,
                worktreeBindingState: context.worktreeBindingState
            )
        )
    }

    private func oraclePackagingLookupContext(owner: AgentOracleOwner) async throws -> WorkspaceLookupContext {
        try await requiredOracleLookupContext(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: owner.agentSessionID,
                worktreeBindingState: owner.worktreeBindingState
            )
        )
    }

    private func requiredOracleLookupContext(
        source: AgentWorkspaceLookupContextSource
    ) async throws -> WorkspaceLookupContext {
        do {
            return try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: source,
                store: promptVM.workspaceFileContextStore
            )
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }

    private func oracleSendTabContext(
        from context: TabContextSnapshot,
        owner: AgentOracleOwner = AgentOracleOwner(
            agentSessionID: nil,
            runID: nil,
            worktreeBindingState: .notApplicable
        ),
        origin: OracleSendOrigin,
        mode: String,
        attachmentRequests: [OracleAttachmentRequest] = []
    ) async throws -> OracleViewModel.OracleSendTabContext {
        let stabilizedContext = await stabilizedVirtualContext(context)
        let lookupContext = try await oraclePackagingLookupContext(for: stabilizedContext)
        let attachments = try await loadOracleImages(
            attachmentRequests,
            lookupContext: lookupContext,
            sessionAttachmentPaths: sessionAttachmentPaths(
                for: attachmentRequests,
                tabID: stabilizedContext.tabID,
                owner: owner
            )
        )
        let reviewGitContext = await promptVM.freezePromptGitReviewContext(
            workspaceID: stabilizedContext.workspaceID,
            tabID: stabilizedContext.tabID,
            sessionID: owner.agentSessionID,
            bindings: owner.worktreeBindingState.bindings ?? stabilizedContext.worktreeBindings,
            base: "HEAD"
        )
        let directPackaging = OracleViewModel.OracleSendPackagingContext(
            sourceTabID: stabilizedContext.tabID,
            sourceWorkspaceID: stabilizedContext.workspaceID,
            sourceSelectionRevision: stabilizedContext.selectionRevision,
            sourceAgentSessionID: owner.agentSessionID,
            sourceAgentRunID: owner.runID,
            promptText: stabilizedContext.promptText,
            selection: stabilizedContext.selection,
            lookupContext: lookupContext,
            reviewGitContext: reviewGitContext,
            provenance: .direct
        )
        let packaging = try await reviewPackaging(
            mode: mode,
            conversationTabID: stabilizedContext.tabID,
            conversationWorkspaceID: stabilizedContext.workspaceID,
            owner: owner,
            direct: directPackaging
        )
        return OracleViewModel.OracleSendTabContext(
            tabID: stabilizedContext.tabID,
            workspaceID: stabilizedContext.workspaceID,
            origin: origin,
            agentModeSessionID: owner.agentSessionID,
            agentModeRunID: owner.runID,
            packaging: packaging,
            attachments: attachments
        )
    }

    /// Exact image files the owning Agent session attached itself; empty without an owner.
    private func sessionAttachmentPaths(
        for requests: [OracleAttachmentRequest],
        tabID: UUID,
        owner: AgentOracleOwner
    ) -> [String] {
        guard !requests.isEmpty, let targetWindow = try? requireTargetWindow() else { return [] }
        return targetWindow.agentModeViewModel.oracleAuthorizedAttachmentPaths(
            tabID: tabID,
            agentSessionID: owner.agentSessionID
        )
    }

    private func loadOracleImages(
        _ requests: [OracleAttachmentRequest],
        lookupContext: WorkspaceLookupContext,
        sessionAttachmentPaths: [String]
    ) async throws -> [OracleAttachment] {
        guard !requests.isEmpty else { return [] }
        let storeRoots = await promptVM.workspaceFileContextStore.rootRefs(scope: lookupContext.rootScope)
        let representedPhysicalPaths = Set(storeRoots.map(\.standardizedFullPath))
        let namespace = lookupContext.exactFileNamespace(storeRoots: storeRoots)

        // Pure in-memory projection: merge every represented binding's logical aliases under
        // its physical root. Root capture itself runs off the main actor inside
        // deriveAuthorityDetached, and a root that fails to capture is isolated so it only
        // fails the image requests that actually resolve under it.
        var physicalRootOrder: [String] = []
        var logicalRootsByPhysicalPath: [String: [String]] = [:]
        for binding in namespace.rootBindings
            where representedPhysicalPaths.contains(binding.lookupRoot.standardizedFullPath)
        {
            let physicalRootPath = binding.lookupRoot.standardizedFullPath
            if logicalRootsByPhysicalPath[physicalRootPath] == nil {
                physicalRootOrder.append(physicalRootPath)
                logicalRootsByPhysicalPath[physicalRootPath] = []
            }
            for logicalRootPath in [physicalRootPath] + binding.clientRoots.map(\.standardizedFullPath)
                where !(logicalRootsByPhysicalPath[physicalRootPath] ?? []).contains(logicalRootPath)
            {
                logicalRootsByPhysicalPath[physicalRootPath]?.append(logicalRootPath)
            }
        }
        let rootSpecs = physicalRootOrder.map {
            OracleImageRootSpec(
                physicalRootPath: $0,
                logicalRootPaths: logicalRootsByPhysicalPath[$0] ?? [$0]
            )
        }
        do {
            let authority = try await OracleAttachmentLoader.deriveAuthorityDetached(
                rootSpecs: rootSpecs,
                sessionAttachmentPaths: sessionAttachmentPaths
            )
            return try await OracleAttachmentLoader.loadDetached(
                requests: requests,
                authority: authority
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }

    private func reviewPackaging(
        mode: String,
        conversationTabID: UUID,
        conversationWorkspaceID: UUID?,
        owner: AgentOracleOwner,
        direct: OracleViewModel.OracleSendPackagingContext
    ) async throws -> OracleViewModel.OracleSendPackagingContext {
        guard mode == "review" else { return direct }
        guard let delegated = try await resolveDelegatedReviewPackaging(
            conversationTabID,
            conversationWorkspaceID,
            owner.agentSessionID,
            owner.runID
        ) else {
            return direct
        }
        guard owner.agentSessionID != nil, owner.runID != nil else {
            throw MCPError.invalidParams(
                "Delegated Oracle review packaging requires an exact Agent Mode session and run"
            )
        }
        guard delegated.sourceWorkspaceID == conversationWorkspaceID else {
            throw MCPError.invalidParams(
                "Delegated Oracle review packaging belongs to a different workspace"
            )
        }
        guard case .delegated = delegated.provenance else {
            throw MCPError.internalError(
                "Delegated Oracle review packaging is missing delegation provenance"
            )
        }
        return delegated
    }
}
