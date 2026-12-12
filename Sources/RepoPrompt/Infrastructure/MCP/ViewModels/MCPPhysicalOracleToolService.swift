import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

@MainActor
struct MCPPhysicalOracleToolService {
    typealias RequestMetadata = MCPRequestMetadata
    typealias ResolvedTabContextSnapshot = MCPResolvedTabContextSnapshot
    typealias TabContextSnapshot = MCPTabContextSnapshot
    typealias SendChat = @MainActor @Sendable (
        _ args: [String: Value],
        _ promptVM: PromptViewModel,
        _ tabContext: OracleSendTabContext?
    ) async throws -> [String: Value]
    typealias StabilizedVirtualContext = @MainActor @Sendable (
        _ context: TabContextSnapshot
    ) async -> TabContextSnapshot
    typealias ResolveDelegatedReviewPackaging = @MainActor @Sendable (
        _ conversationTabID: UUID,
        _ conversationWorkspaceID: UUID?,
        _ conversationAgentSessionID: UUID?,
        _ conversationAgentRunID: UUID?
    ) async throws -> OracleSendPackagingContext?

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
    let withHeartbeat: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String, _ operation: @escaping MCPOracleToolService.ChatSendOperation) async throws -> [String: Value]
    let sendChat: SendChat
    let exportOracleResponse: MCPOracleToolService.ExportOracleResponse
    var requireLiveReply: @MainActor @Sendable () async throws -> Void = {}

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

        try MCPOracleToolService.validateChatLog(args)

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

    private func captureAskOracle(_ request: MCPAgentOracleCapture, historyTicket: OracleHistoryAdmission.Ticket?) async throws -> (OracleSendTabContext, OracleExportDestination?) {
        let targetWindow = try requireTargetWindow()
        let workspace = targetWindow.workspaceManager.activeWorkspace
        if let historyTicket, workspace?.id != historyTicket.workspaceID { throw MCPFileToolAuthorityFailure.superseded }

        let tabID = try await resolveTabIDForAgentMode(request.arguments, request.connectionID)
        let requestContext = try? await requireCurrentTabContext(askOracleToolName)
        let virtualContext = (requestContext?.tabID == tabID) ? requestContext : nil
        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: virtualContext)
        var tabContext: OracleSendTabContext
        if let virtualContext, virtualContext.tabID == tabID {
            tabContext = try await oracleSendTabContext(
                from: virtualContext,
                owner: owner,
                origin: .askOracle,
                mode: request.mode,
                attachmentRequests: request.attachments
            )
        } else {
            guard let tabSnapshot = targetWindow.workspaceManager.composeTabSnapshot(for: tabID) else {
                throw MCPError.internalError("Unable to resolve compose tab context for ask_oracle")
            }
            let lookupContext = try await oraclePackagingLookupContext(owner: owner)
            let attachments = try await loadOracleImages(
                request.attachments,
                lookupContext: lookupContext,
                sessionAttachmentPaths: sessionAttachmentPaths(
                    for: request.attachments,
                    tabID: tabID,
                    owner: owner
                )
            )
            let reviewGitContext = await promptVM.freezePromptGitReviewContext(
                workspaceID: workspace?.id,
                tabID: tabID,
                sessionID: owner.agentSessionID,
                bindings: owner.worktreeBindingState.bindings ?? [],
                base: "HEAD"
            )
            let workspaceID = workspace?.id
            let directPackaging = OracleSendPackagingContext(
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
                mode: request.mode,
                conversationTabID: tabID,
                conversationWorkspaceID: workspaceID,
                owner: owner,
                direct: directPackaging
            )
            tabContext = OracleSendTabContext(
                tabID: tabID,
                workspaceID: workspaceID,
                origin: .askOracle,
                agentModeSessionID: owner.agentSessionID,
                agentModeRunID: owner.runID,
                packaging: packaging,
                attachments: attachments
            )
        }

        // Both foreground and background sends resolve models after this capture.
        let settings = promptVM.apiSettingsViewModel
        try await settings?.awaitInitialCLIAvailability()
        try await requireLiveReply()
        try Task.checkCancellation()
        guard (try? requireTargetWindow()) === targetWindow, !targetWindow.isClosing,
              targetWindow.workspaceManager.activeWorkspaceID == workspace?.id,
              tabContext.workspaceID == workspace?.id,
              promptVM.apiSettingsViewModel === settings
        else { throw MCPFileToolAuthorityFailure.superseded }
        if let historyTicket { try OracleHistoryAdmission.shared.require(historyTicket) }

        if let invocationID = request.invocation.metadata.invocationID {
            tabContext.toolSettlement = targetWindow.agentModeViewModel.oracleToolSettlementCallbacks(tabID: tabID, sessionID: owner.agentSessionID, runID: owner.runID, invocationID: invocationID, toolName: askOracleToolName)
        }

        let exportDestination: OracleExportDestination? = if request.exportResponse {
            try MCPServerViewModel.makeOracleExportDestination(
                workspace: workspace,
                windowID: targetWindow.windowID,
                tabID: tabID,
                lookupContext: tabContext.packaging.lookupContext ?? .visibleWorkspace
            )
        } else {
            nil
        }

        tabContext.historyTicket = historyTicket
        return (tabContext, exportDestination)
    }

    // MARK: - oracle_send

    func executeOracleSend(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        try MCPOracleToolService.validateOracleArguments(toolName: MCPWindowToolName.oracleSend, args: args)
        try MCPOracleToolService.validateCommonOracleArgs(args)
        let attachmentRequests = try OracleAttachmentContract.parseArguments(args)
        let message = (args["message"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "chat"
        let exportResponse = try MCPOracleToolService.parseExportResponseFlag(args)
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
        var tabContext: OracleSendTabContext? = nil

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
            let groupResult = try MCPOracleToolService.decodeOracleGroupResultForExport(result)
            let normalizedChatID = args["chat_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            result = try await MCPOracleToolService.exportSettledOracleResponse(result, export: exportOracleResponse, request: OracleExportRequest(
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
    func exportSettledOracleResponse(_ reply: [String: Value], request: OracleExportRequest) async throws -> [String: Value] {
        try await MCPOracleToolService.exportSettledOracleResponse(reply, export: exportOracleResponse, request: request)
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

        if agentModeViewModel.refusedWorkspaceActivationOwner != nil {
            return AgentOracleOwner(
                agentSessionID: storedSessionID,
                runID: tabContext?.runID,
                worktreeBindingState: agentModeViewModel.mcpWorktreeBindingState(
                    sessionID: storedSessionID,
                    tabID: tabID
                )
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
    ) async throws -> OracleSendTabContext {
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
        let directPackaging = OracleSendPackagingContext(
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
        return OracleSendTabContext(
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
        try await MCPOracleToolService.loadOracleImages(requests, store: promptVM.workspaceFileContextStore, lookupContext: lookupContext, sessionAttachmentPaths: sessionAttachmentPaths)
    }

    private func reviewPackaging(
        mode: String,
        conversationTabID: UUID,
        conversationWorkspaceID: UUID?,
        owner: AgentOracleOwner,
        direct: OracleSendPackagingContext
    ) async throws -> OracleSendPackagingContext {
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

extension MCPPhysicalOracleToolService {
    var backgroundRegistry: OracleBackgroundInvocationRegistry {
        OracleBackgroundInvocationRegistry.shared
    }

    func startBackgroundOracle(args: [String: Value], tabContext: OracleSendTabContext, caller: OracleBackgroundCaller, invocationID: UUID, publicationHandoff: MCPToolPublicationHandoff? = nil) async throws -> Value {
        let context = OracleViewModel.backgroundOracleContext(tabContext)
        let execution = try oracleVM.agentOracleExecution(context: context) {
            guard caller.bindingIsCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
        }
        return try await backgroundControl.start(args: args, caller: caller, invocationID: invocationID, publicationHandoff: publicationHandoff, prepare: {
            try await execution.prepareBackground(args, context: context, worker: execution)
        })
    }

    var backgroundControl: OracleBackgroundControl {
        .init(store: oracleVM.oracleConversationStore, projectionMatches: backgroundProjectionMatches, querySnapshot: { query, caller in
            let live = await oracleVM.backgroundOracleQuerySnapshot(query)
            // A presenter may already have hydrated the committed reply without a local finalization event.
            if live.0 != nil || live.1?.isFinalized == false { return .init(outcome: live.0, finalized: live.1?.isFinalized == true, text: live.1?.content) }
            guard let history = backgroundHistory(for: caller) else { return .init(outcome: nil, finalized: false, text: nil) }
            return await history.querySnapshot(query)
        }, recoverStandalone: { handle, caller in
            guard let workspace = oracleVM.workspaceManager.workspace(withID: caller.owner.workspaceID) else { return .notFound }
            return await oracleVM.chatData.recoverStandaloneTurn(
                chatID: handle.chatID, turnID: handle.turnID, workspace: workspace,
                tabID: caller.owner.binding.tabID, agentSessionID: caller.owner.binding.sessionID
            )
        }, resolveOwnedStandaloneChatID: { raw, caller in
            await backgroundHistory(for: caller)?.ownedStandaloneChatID(raw)
        })
    }

    private func backgroundHistory(for caller: OracleBackgroundCaller) -> OracleConversationHistory? {
        guard let workspace = oracleVM.workspaceManager.workspace(withID: caller.owner.workspaceID) else { return nil }
        return OracleConversationHistory(
            workspace: workspace,
            data: oracleVM.chatData,
            tabID: caller.owner.binding.tabID,
            sessionID: caller.owner.binding.sessionID,
            runID: caller.runID
        )
    }

    func backgroundBusyAfterClaim(args: [String: Value], caller: OracleBackgroundCaller?) async -> Value? {
        await backgroundControl.backgroundBusyAfterClaim(args: args, caller: caller)
    }

    func backgroundBusyContinuation(chatID: String, caller: OracleBackgroundCaller) async -> Value? {
        await backgroundControl.backgroundBusyContinuation(chatID: chatID, caller: caller)
    }

    func executeBackgroundOracleControl(args: [String: Value], invocation: ToolInvocationContext, cancel: Bool) async throws -> Value {
        let caller = try await backgroundCaller(args: args, invocation: invocation, tool: cancel ? askOracleToolName : oracleChatLogToolName)
        return try await backgroundControl.executeBackgroundOracleControl(args: args, caller: caller, cancel: cancel)
    }

    private func backgroundProjectionMatches(_ group: OracleGroupDocument, provenance: OracleBackgroundExecution, caller: OracleBackgroundCaller) -> Bool {
        for member in group.members {
            do {
                if let index = try oracleVM.validatedOracleProjectionIndex(member: member, group: group, workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID) {
                    let projection = oracleVM.sessions[index]
                    guard projection.agentModeSessionID == provenance.agentSessionID,
                          projection.agentModeRunID == provenance.agentRunID else { return false }
                }
            } catch { return false }
        }
        return true
    }

    func captureHistoryAdmission(_ args: [String: Value]) throws -> OracleHistoryAdmission.Ticket? {
        guard try OracleBackgroundContract.operation(args, read: false) == "send",
              let id = oracleVM.workspaceManager.activeWorkspaceID else { return nil }
        return try OracleHistoryAdmission.shared.capture(workspaceID: id)
    }

    func executeAskOracle(args: [String: Value], invocationContext: ToolInvocationContext, historyTicket: OracleHistoryAdmission.Ticket? = nil) async throws -> Value {
        let admission = try historyTicket ?? captureHistoryAdmission(args)
        let result = try await MCPAgentOracleTool(
            capture: { try await captureAskOracle($0, historyTicket: admission) }, sendChat: { try await sendChat($0, promptVM, $1) },
            unsupportedBackground: { OracleBackgroundControl.backgroundEnvelope(.unsupported, reason: $0) },
            backgroundCaller: backgroundCaller, admitsStart: { $0.admitsStart() }, backgroundControl: executeBackgroundOracleControl,
            startBackground: startBackgroundOracle, busyContinuation: backgroundBusyContinuation, busyAfterClaim: backgroundBusyAfterClaim,
            sendStageProgress: sendStageProgress, withHeartbeat: withHeartbeat, export: exportOracleResponse
        ).executeAskOracle(args: args, invocationContext: invocationContext)
        try await requireLiveReply()
        return result
    }
}
