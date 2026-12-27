import Foundation
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptShared
import SwiftUI

func activeContextBuilderItems(in rows: [AgentChatItem]) -> (callID: UUID?, resultID: UUID?) {
    let latestContextBuilderCall = rows.last(where: { item in
        item.kind == .toolCall && normalizedToolCardName(item.toolName) == "context_builder"
    })
    let latestContextBuilderResult = rows.last(where: { item in
        item.kind == .toolResult && normalizedToolCardName(item.toolName) == "context_builder"
    })
    let activeContextBuilderCallID: UUID? = {
        guard let call = latestContextBuilderCall else { return nil }
        if let result = latestContextBuilderResult,
           result.sequenceIndex > call.sequenceIndex
        {
            return nil
        }
        return call.id
    }()
    let activeContextBuilderResultID: UUID? = {
        guard let result = latestContextBuilderResult else { return nil }
        if let call = latestContextBuilderCall,
           call.sequenceIndex > result.sequenceIndex
        {
            return nil
        }
        return result.id
    }()
    return (activeContextBuilderCallID, activeContextBuilderResultID)
}

func normalizedToolCardName(_ name: String?) -> String? {
    RepoPromptAgentRuntime.normalizedToolCardName(name)
}

func isAutoExpandableEditToolResult(_ item: AgentChatItem) -> Bool {
    guard item.kind == .toolResult,
          let toolName = normalizedToolCardName(item.toolName)?.lowercased()
    else { return false }
    return toolName == "apply_edits" || toolName == "apply_patch" || toolName == "edit"
}

enum AgentOracleToolRouting {
    static func operationPopoverUserInfo(
        openContext: AgentOracleOpenContext?,
        chatID: String?,
        tabID: UUID? = nil,
        presentation: AgentOraclePopoverPresentation = .standard
    ) -> [AnyHashable: Any]? {
        AgentOraclePopoverRoute(
            openContext: openContext,
            chatID: chatID,
            tabID: tabID,
            presentation: presentation
        )?.notificationUserInfo
    }

    static func latestPopoverUserInfo(
        openContext: AgentOracleOpenContext?,
        tabID: UUID? = nil
    ) -> [AnyHashable: Any]? {
        AgentOracleLatestPopoverRoute(
            openContext: openContext,
            tabID: tabID
        )?.notificationUserInfo
    }
}

struct ContextBuilderCardContext {
    let tabID: UUID?
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let activeContextBuilderCallItemID: UUID?
    let activeContextBuilderResultItemID: UUID?
    let oracleOpenContext: AgentOracleOpenContext?
    let showRunScopedToolCancel: Bool
    let cancelActiveToolsAction: (() -> Void)?

    init(
        tabID: UUID?,
        contextBuilderAgentVM: ContextBuilderAgentViewModel,
        activeContextBuilderCallItemID: UUID?,
        activeContextBuilderResultItemID: UUID?,
        oracleOpenContext: AgentOracleOpenContext?,
        showRunScopedToolCancel: Bool = false,
        cancelActiveToolsAction: (() -> Void)? = nil
    ) {
        self.tabID = tabID
        self.contextBuilderAgentVM = contextBuilderAgentVM
        self.activeContextBuilderCallItemID = activeContextBuilderCallItemID
        self.activeContextBuilderResultItemID = activeContextBuilderResultItemID
        self.oracleOpenContext = oracleOpenContext
        self.showRunScopedToolCancel = showRunScopedToolCancel
        self.cancelActiveToolsAction = cancelActiveToolsAction
    }
}

enum ToolCardRouter {
    static let knownResultTools: Set<String> = [
        "bash",
        "read",
        "read_file",
        "apply_edits",
        "apply_patch",
        "edit",
        "file_search",
        "search",
        "web_read",
        "get_file_tree",
        "get_code_structure",
        "file_actions",
        "manage_selection",
        "workspace_context",
        "prompt",
        "ask_oracle",
        "oracle_utils",
        "oracle_chat_log",
        "bind_context",
        "manage_workspaces",
        "git",
        "manage_worktree",
        "context_builder",
        "request_user_input",
        "agent_explore",
        "agent_run",
        "agent_manage",
        "agent_session_link",
        "app_settings"
    ]

    static func callView(
        for item: AgentChatItem,
        isReadOnly: Bool = false,
        oracleOpenContext: AgentOracleOpenContext? = nil,
        contextBuilder: ContextBuilderCardContext? = nil,
        showRunScopedToolCancel: Bool = false,
        cancelActiveToolsAction: (() -> Void)? = nil
    ) -> AnyView {
        let normalized = normalizedToolCardName(item.toolName)
        let key = normalized?.lowercased()
        if key == "agent_session_link" {
            return AnyView(AgentSessionLinkToolCard(
                item: item,
                allowsSessionNavigation: !isReadOnly,
                showRunScopedToolCancel: showRunScopedToolCancel,
                cancelActiveToolsAction: cancelActiveToolsAction
            ))
        }
        let presentation = callPresentation(for: item)
        let subtitle = presentation?.subtitle ?? callSubtitle(for: key, argsJSON: item.toolArgsJSON)
        return AnyView(
            ToolCallCard(
                item: item,
                title: presentation?.title ?? toolDisplayName(for: normalized ?? item.toolName),
                subtitle: subtitle,
                oracleOpenContext: oracleOpenContext,
                showRunScopedToolCancel: showRunScopedToolCancel,
                cancelActiveToolsAction: cancelActiveToolsAction
            )
        )
    }

    static func resultView(
        for item: AgentChatItem,
        isReadOnly: Bool = false,
        isMostRecentEditBubble: Bool = true,
        oracleOpenContext: AgentOracleOpenContext? = nil,
        contextBuilder: ContextBuilderCardContext? = nil,
        promptManager: PromptViewModel? = nil
    ) -> AnyView {
        let normalized = normalizedToolCardName(item.toolName)
        let key = normalized?.lowercased()
        switch key {
        case "bash":
            return AnyView(BashResultCard(item: item))
        case "read":
            return AnyView(NativeReadResultCard(item: item))
        case "read_file":
            return AnyView(ReadFileResultCard(item: item))
        case "apply_edits":
            return AnyView(ApplyEditsResultCard(item: item, isMostRecentEdit: isMostRecentEditBubble))
        case "apply_patch":
            return AnyView(ApplyPatchResultCard(item: item, isMostRecentEdit: isMostRecentEditBubble))
        case "edit":
            return AnyView(CursorNativeEditResultCard(item: item, isMostRecentEdit: isMostRecentEditBubble))
        case "file_search":
            return AnyView(FileSearchResultCard(item: item))
        case "search":
            return AnyView(WebSearchResultCard(item: item, normalizedToolName: "search"))
        case "web_read":
            return AnyView(WebSearchResultCard(item: item, normalizedToolName: "web_read"))
        case "get_file_tree":
            return AnyView(FileTreeResultCard(item: item))
        case "get_code_structure":
            return AnyView(CodeStructureResultCard(item: item))
        case "file_actions":
            return AnyView(FileActionResultCard(item: item))
        case "manage_selection":
            return AnyView(ManageSelectionResultCard(item: item))
        case "workspace_context":
            return AnyView(WorkspaceContextResultCard(item: item))
        case "prompt":
            return AnyView(PromptResultCard(item: item, promptManager: promptManager, autoExpandExports: !isReadOnly))
        case "ask_oracle", "oracle_send":
            return AnyView(ChatSendResultCard(item: item, oracleOpenContext: oracleOpenContext))
        case "oracle_chat_log":
            return AnyView(ChatsResultCard(item: item))
        case "chat_send":
            return AnyView(ChatSendResultCard(item: item, oracleOpenContext: oracleOpenContext))
        case "chats":
            return AnyView(ChatsResultCard(item: item))
        case "list_models":
            return AnyView(ListModelsResultCard(item: item))
        case "bind_context":
            return AnyView(UnknownToolResultCard(item: item, title: toolDisplayName(for: normalized ?? item.toolName)))
        case "manage_workspaces":
            return AnyView(ManageWorkspacesResultCard(item: item))
        case "git":
            return AnyView(GitResultCard(item: item))
        case "manage_worktree":
            if isWorktreeMergeOp(item.toolArgsJSON) || isWorktreeMergeResult(item.toolResultJSON) {
                return AnyView(ToolResultWorktreeMergeCard(item: item))
            }
            return AnyView(UnknownToolResultCard(item: item, title: toolDisplayName(for: normalized ?? item.toolName)))
        case "context_builder":
            return AnyView(UnknownToolResultCard(item: item, title: toolDisplayName(for: normalized ?? item.toolName)))
        case "agent_explore":
            return AnyView(AgentExploreResultCard(item: item))
        case "agent_run":
            return AnyView(AgentRunResultCard(item: item))
        case "agent_manage":
            return AnyView(AgentManageResultCard(item: item))
        case "agent_session_link":
            return AnyView(AgentSessionLinkToolCard(item: item, allowsSessionNavigation: !isReadOnly))
        case "app_settings":
            return AnyView(AppSettingsResultCard(item: item))
        default:
            if let presentation = NativeToolCardPresentationBuilder.build(item: item, normalizedToolName: key) {
                let header = ToolCardSingleLineHeader(
                    iconName: toolIcon(for: key ?? item.toolName),
                    iconColor: ToolCardAccentResolver.color(for: key ?? item.toolName),
                    title: presentation.summary.title,
                    subtitle: nonEmptyToolCardSummary(presentation.summary.inlineSummaryText, fallbackStatusFor: item),
                    status: ToolCardStatus.fromRenderStatus(presentation.summary.status),
                    timestamp: item.timestamp
                )
                if !presentation.isExpandable, header.status != .running {
                    return AnyView(ToolCardSummaryRow(header: header).equatable())
                }
                return AnyView(NativeToolResultCard(item: item, header: header, isExpandable: presentation.isExpandable))
            }
            return AnyView(UnknownToolResultCard(item: item, title: toolDisplayName(for: normalized ?? item.toolName)))
        }
    }

    struct ToolCallPresentation: Equatable {
        let title: String
        let subtitle: String?
    }

    static func callPresentation(for item: AgentChatItem) -> ToolCallPresentation? {
        let normalized = normalizedToolCardName(item.toolName)?.lowercased()
        guard let webPresentation = AgentWebToolActionPresentation.classify(
            rawToolName: item.toolName,
            normalizedToolName: normalized,
            argsJSON: item.toolArgsJSON,
            resultJSON: nil
        ) else { return nil }
        return ToolCallPresentation(title: webPresentation.title, subtitle: webPresentation.subtitle)
    }

    static func callSubtitle(for toolName: String?, argsJSON: String?) -> String? {
        let normalized = normalizedToolCardName(toolName)?.lowercased() ?? toolName?.lowercased()
        return ToolCardSubtitleBuilder.subtitle(for: normalized, argsJSON: argsJSON)
    }

    static func isWorktreeMergeOp(_ argsJSON: String?) -> Bool {
        guard let argsJSON,
              let data = argsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = object["op"] as? String
        else { return false }
        return isWorktreeMergeOpName(op)
    }

    static func isWorktreeMergeResult(_ resultJSON: String?) -> Bool {
        guard let reply = ToolJSON.decode(ToolResultDTOs.ManageWorktreeReplyDTO.self, from: resultJSON) else {
            return false
        }
        return reply.merge != nil || isWorktreeMergeOpName(reply.op)
    }

    private static func isWorktreeMergeOpName(_ op: String) -> Bool {
        ["preview", "apply", "status", "continue", "abort"].contains(op.lowercased())
    }
}

private enum ToolCardSubtitleBuilder {
    static func subtitle(for toolName: String?, argsJSON: String?) -> String? {
        switch toolName {
        case "agent_session_link":
            return AgentSessionLinkCardPresentation.build(argsJSON: argsJSON)?.subtitle()
        case "read":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.NativeReadArgs.self, from: argsJSON),
               let path = args.filePath ?? args.path,
               !path.isEmpty
            {
                return shortenPath(path)
            }
        case "read_file":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.ReadFileArgs.self, from: argsJSON),
               let path = args.path
            {
                return shortenPath(path)
            }
        case "apply_edits":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.ApplyEditsArgs.self, from: argsJSON),
               let path = args.path
            {
                return shortenPath(path)
            }
        case "apply_patch":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.ApplyPatchArgs.self, from: argsJSON) {
                if let path = args.path, !path.isEmpty {
                    return shortenPath(path)
                }
                if let paths = args.paths, !paths.isEmpty {
                    let first = shortenPath(paths[0])
                    if paths.count == 1 {
                        return first
                    }
                    return "\(first) (+\(paths.count - 1) more)"
                }
                if let changeCount = args.changeCount, changeCount > 0 {
                    return "\(changeCount) file\(changeCount == 1 ? "" : "s")"
                }
            }
        case "file_search":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.FileSearchArgs.self, from: argsJSON) {
                let patternPart = args.pattern.map { "\"\($0)\"" }
                let scopePart: String? = {
                    let scopePaths = args.scopePaths
                    guard !scopePaths.isEmpty else { return nil }
                    let first = shortenPath(scopePaths[0])
                    if scopePaths.count == 1 {
                        return "scope: \(first)"
                    }
                    return "scope: \(first) (+\(scopePaths.count - 1) more)"
                }()
                let parts = [patternPart, scopePart].compactMap(\.self)
                return parts.isEmpty ? nil : parts.joined(separator: " • ")
            }
        case "get_file_tree":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.FileTreeArgs.self, from: argsJSON) {
                return fileTreeSubtitle(args: args)
            }
        case "get_code_structure":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.CodeStructureArgs.self, from: argsJSON) {
                let target = if let count = args.paths?.count, count > 0 {
                    "\(count) path\(count == 1 ? "" : "s")"
                } else {
                    "selection"
                }
                if let expand = args.expand {
                    let depth = args.depth ?? 1
                    return "\(target) • \(expand), depth \(depth)"
                }
                return target
            }
        case "file_actions":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.FileActionsArgs.self, from: argsJSON),
               let path = args.path
            {
                if let newPath = args.newPath, !newPath.isEmpty {
                    return "\(shortenPath(path)) → \(shortenPath(newPath))"
                }
                return shortenPath(path)
            }
        case "manage_selection":
            if let op = ToolJSON.decodeArgs(ToolArgsDTOs.ManageSelectionArgs.self, from: argsJSON)?.op,
               !op.isEmpty
            {
                return op
            }
        case "workspace_context":
            if let include = ToolJSON.decodeArgs(ToolArgsDTOs.WorkspaceContextArgs.self, from: argsJSON)?.include,
               !include.isEmpty
            {
                return include.joined(separator: ", ")
            }
        case "prompt":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.PromptArgs.self, from: argsJSON) {
                if let opRaw = args.op?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !opRaw.isEmpty
                {
                    let op = opRaw.lowercased()
                    switch op {
                    case "export":
                        var parts = ["export"]
                        if let path = args.path, !path.isEmpty {
                            parts.append(shortenPath(path))
                        }
                        if let preset = args.copyPreset, !preset.isEmpty {
                            parts.append("preset: \(preset)")
                        }
                        return parts.joined(separator: " • ")
                    case "set", "append":
                        if let text = args.text, !text.isEmpty {
                            return "\(op) • \(text.count) chars"
                        }
                    case "select_preset":
                        if let preset = args.preset, !preset.isEmpty {
                            return "\(op) • \(preset)"
                        }
                    default:
                        break
                    }
                    return op
                }
                if let path = args.path, !path.isEmpty { return shortenPath(path) }
            }
        case "ask_oracle":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.AskOracleArgs.self, from: argsJSON) {
                if let mode = args.mode, !mode.isEmpty {
                    return mode
                }
                if let message = args.message, !message.isEmpty {
                    return "\"\(message)\""
                }
            }
        case "oracle_chat_log":
            if let chatID = stringArgument(from: argsJSON, keys: ["chat_id"]), !chatID.isEmpty {
                return chatID
            }
            if let limit = stringArgument(from: argsJSON, keys: ["limit"]), !limit.isEmpty {
                return "limit=\(limit)"
            }
        case "chats":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.ChatsArgs.self, from: argsJSON) {
                if let action = args.action, !action.isEmpty { return action }
                if let chatID = args.chatID, !chatID.isEmpty { return chatID }
            }
        case "bind_context":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.BindContextArgs.self, from: argsJSON) {
                let op = args.op?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if let contextID = args.contextID, !contextID.isEmpty {
                    return op.isEmpty ? contextID : "\(op) • \(contextID)"
                }
                if let windowID = args.windowID {
                    return op.isEmpty ? "window \(windowID)" : "\(op) • window \(windowID)"
                }
                if !op.isEmpty { return op }
            }
        case "manage_workspaces":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.ManageWorkspacesArgs.self, from: argsJSON) {
                if let action = args.action, !action.isEmpty { return action }
                if let workspace = args.workspace, !workspace.isEmpty { return workspace }
            }
        case "git":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.GitArgs.self, from: argsJSON),
               let op = args.op,
               !op.isEmpty
            {
                return op
            }
        case "manage_worktree":
            if let op = stringArgument(from: argsJSON, keys: ["op"]), !op.isEmpty {
                var parts = [op.lowercased()]
                if ToolCardRouter.isWorktreeMergeOp(argsJSON) {
                    if let operationID = stringArgument(from: argsJSON, keys: ["operation_id"]),
                       !operationID.isEmpty
                    {
                        parts.append(operationID)
                    } else if let target = stringArgument(from: argsJSON, keys: ["target"]),
                              !target.isEmpty
                    {
                        parts.append(target)
                    }
                }
                return parts.joined(separator: " • ")
            }
        case "bash", "shell", "local_shell", "unified_exec", "exec_command", "run_shell_command":
            if let command = stringArgument(from: argsJSON, keys: ["command", "cmd", "input", "text", "value", "argv", "args"]),
               !command.isEmpty
            {
                return command
            }
        case "search":
            if let query = stringArgument(from: argsJSON, keys: AgentWebToolPayloadKeys.legacySearchQueryKeys),
               !query.isEmpty
            {
                return "\"\(query)\""
            }
        case "agent_explore":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.AgentExploreArgs.self, from: argsJSON) {
                let op = args.op?.lowercased() ?? "start"
                switch op {
                case "start":
                    var parts = [op]
                    if let count = args.messages?.count, count > 1 {
                        parts.append("\(count) probes")
                    }
                    parts.append(agentControlWaitLabel(detach: args.detach, timeout: args.timeout))
                    return parts.joined(separator: " • ")
                case "cancel":
                    var parts = [op]
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        parts.append(sessionID)
                    }
                    return parts.joined(separator: " • ")
                case "poll", "wait":
                    var parts = [op]
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        parts.append(sessionID)
                    } else if let sessionIDs = args.sessionIDs, !sessionIDs.isEmpty {
                        parts.append("\(sessionIDs.count) sessions")
                    }
                    if op == "wait" {
                        parts.append(agentControlWaitLabel(detach: false, timeout: args.timeout))
                    }
                    return parts.joined(separator: " • ")
                default:
                    return op
                }
            }
        case "agent_run":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.AgentRunArgs.self, from: argsJSON) {
                let op = args.op?.lowercased() ?? "start"
                let workflowLabel: String? = {
                    let name = args.workflowName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !name.isEmpty { return name }
                    let id = args.workflowID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return id.isEmpty ? nil : id
                }()
                switch op {
                case "start":
                    var parts: [String] = [op]
                    if let workflowLabel {
                        parts.append(workflowLabel)
                    }
                    if let agent = args.agent, !agent.isEmpty {
                        parts.append(agent)
                    }
                    if let model = args.model, !model.isEmpty {
                        parts.append(model)
                    }
                    parts.append(agentControlWaitLabel(detach: args.detach, timeout: args.timeout))
                    return parts.joined(separator: " • ")
                case "poll", "wait", "cancel":
                    var parts = [op]
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        parts.append(sessionID)
                    }
                    if op == "wait" {
                        parts.append(agentControlWaitLabel(detach: false, timeout: args.timeout))
                    }
                    return parts.joined(separator: " • ")
                case "steer":
                    var parts = [op]
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        parts.append(sessionID)
                    }
                    if let workflowLabel {
                        parts.append(workflowLabel)
                    }
                    if args.wait == true || args.timeoutSeconds != nil {
                        parts.append(agentControlWaitLabel(detach: false, timeout: args.timeoutSeconds ?? args.timeout))
                    }
                    return parts.joined(separator: " • ")
                case "respond":
                    var parts = [op]
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        parts.append(sessionID)
                    }
                    if let workflowLabel {
                        parts.append(workflowLabel)
                    }
                    return parts.joined(separator: " • ")
                default:
                    return op
                }
            }
        case "app_settings":
            return AppSettingsCardPresentationBuilder.callSubtitle(argsJSON: argsJSON)
        case "agent_manage":
            if let args = ToolJSON.decodeArgs(ToolArgsDTOs.AgentManageArgs.self, from: argsJSON) {
                let op = args.op?.lowercased() ?? "list_sessions"
                switch op {
                case "list_agents", "list_workflows":
                    return op.replacingOccurrences(of: "_", with: " ")
                case "list_sessions":
                    var filters: [String] = []
                    if let name = args.name, !name.isEmpty { filters.append(name) }
                    if let state = args.state, !state.isEmpty { filters.append(state) }
                    let suffix = filters.isEmpty ? nil : filters.joined(separator: " • ")
                    return (["list sessions"] + [suffix].compactMap(\.self)).joined(separator: " • ")
                case "get_log":
                    var parts = ["get log"]
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        parts.append(sessionID)
                    }
                    if let offset = args.offset {
                        parts.append("offset \(offset)")
                    }
                    return parts.joined(separator: " • ")
                case "create_session":
                    if let name = args.sessionName, !name.isEmpty { return "create • \(name)" }
                    if let agent = args.agent, !agent.isEmpty { return "create • \(agent)" }
                    return "create session"
                case "resume_session":
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        return "resume • \(sessionID)"
                    }
                    return "resume session"
                case "stop_session":
                    if let sessionID = args.sessionID, !sessionID.isEmpty {
                        return "stop • \(sessionID)"
                    }
                    return "stop session"
                case "cleanup_sessions":
                    return "cleanup sessions"
                default:
                    return op
                }
            }
        default:
            break
        }
        return nil
    }

    private static func fileTreeSubtitle(args: ToolArgsDTOs.FileTreeArgs) -> String? {
        let treeType = args.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "files"
        if treeType == "roots" {
            return "roots"
        }
        var parts: [String] = [fileTreeModeLabel(args.mode)]
        if let path = args.path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            parts.append(shortenPath(path))
        }
        if let maxDepth = args.maxDepth {
            parts.append("depth \(maxDepth)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    private static func fileTreeModeLabel(_ raw: String?) -> String {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "full":
            "full tree"
        case "folders":
            "folders only"
        case "selected":
            "selected files"
        case "auto", nil, "":
            "auto tree"
        default:
            raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "auto tree"
        }
    }

    private static func agentControlWaitLabel(detach: Bool?, timeout: Double?) -> String {
        if detach == true {
            return "detach"
        }
        guard let timeout else {
            return "wait (default)"
        }
        return timeout <= 0 ? "poll" : "wait ≤\(formatSeconds(timeout))"
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        let rounded = Int(seconds.rounded())
        if rounded % 60 == 0, rounded >= 60 {
            let minutes = rounded / 60
            return minutes == 1 ? "1m" : "\(minutes)m"
        }
        return "\(rounded)s"
    }

    private static func shortenPath(_ path: String) -> String {
        let components = path.split(separator: "/")
        if components.count <= 2 {
            return path
        }
        return "..." + components.suffix(2).joined(separator: "/")
    }

    private static func stringArgument(from argsJSON: String?, keys: [String]) -> String? {
        guard let argsJSON else { return nil }
        let trimmed = argsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if !trimmed.hasPrefix("{"), !trimmed.hasPrefix("[") {
            return AgentToolResultProcessingContext.unquotedCommandText(trimmed) ?? trimmed
        }
        guard let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data, options: [])
        else {
            return nil
        }
        if let extracted = extractStringValue(from: json, keys: keys) {
            return AgentToolResultProcessingContext.unquotedCommandText(extracted) ?? extracted
        }
        return nil
    }

    private static func extractStringValue(from value: Any, keys: [String]) -> String? {
        if let dictionary = value as? [String: Any] {
            for key in keys {
                if let string = dictionary[key] as? String, !string.isEmpty {
                    return string
                }
                if let number = dictionary[key] as? NSNumber {
                    let text = number.stringValue
                    if !text.isEmpty { return text }
                }
                if let nested = dictionary[key],
                   let joined = AgentToolResultProcessingContext.joinedStringArrayValue(from: nested)
                {
                    return joined
                }
                if let nested = dictionary[key],
                   let nestedString = extractStringValue(from: nested, keys: keys)
                {
                    return nestedString
                }
            }
            for nested in dictionary.values {
                if let nestedString = extractStringValue(from: nested, keys: keys) {
                    return nestedString
                }
            }
        }
        if let array = value as? [Any] {
            if let joined = AgentToolResultProcessingContext.joinedStringArrayValue(from: array) {
                return joined
            }
            for element in array {
                if let nestedString = extractStringValue(from: element, keys: keys) {
                    return nestedString
                }
            }
        }
        if let number = value as? NSNumber {
            let text = number.stringValue
            return text.isEmpty ? nil : text
        }
        return nil
    }
}

func oracleToolCallPopoverUserInfo(
    item: AgentChatItem,
    openContext: AgentOracleOpenContext?
) -> [AnyHashable: Any]? {
    guard let toolName = normalizedToolCardName(item.toolName)?.lowercased(),
          toolName == "chat_send" || toolName == "ask_oracle" || toolName == "oracle_send"
    else { return nil }

    if let exact = AgentOracleToolRouting.operationPopoverUserInfo(
        openContext: openContext,
        chatID: AgentOracleAuthoritativeChatIDPolicy.extract(fromSerializedJSON: item.toolResultJSON)
    ) {
        return exact
    }
    guard item.toolResultJSON == nil, item.toolIsError == nil else { return nil }

    if let exact = AgentOracleToolRouting.operationPopoverUserInfo(
        openContext: openContext,
        chatID: AgentOracleAuthoritativeChatIDPolicy.extract(fromSerializedJSON: item.toolArgsJSON)
    ) {
        return exact
    }
    guard AgentOracleAuthoritativeChatIDPolicy.allowsLatestFallback(fromSerializedJSON: item.toolArgsJSON) else {
        return nil
    }
    return AgentOracleToolRouting.latestPopoverUserInfo(openContext: openContext)
}

enum ToolCallCardStateResolver {
    static func status(for item: AgentChatItem) -> ToolCardStatus {
        if item.toolResultJSON != nil || item.toolIsError != nil {
            return ToolResultStatusResolver.resolve(
                toolIsError: item.toolIsError,
                raw: item.toolResultJSON,
                fallback: .running
            )
        }
        return .running
    }
}

struct ToolCallCard: View {
    let item: AgentChatItem
    let title: String
    let subtitle: String?
    let oracleOpenContext: AgentOracleOpenContext?
    let showRunScopedToolCancel: Bool
    let cancelActiveToolsAction: (() -> Void)?
    let subtitleAccessory: AnyView?
    @AgentTranscriptDisclosure("ToolCallCard") private var isExpanded = false

    init(
        item: AgentChatItem,
        title: String,
        subtitle: String?,
        oracleOpenContext: AgentOracleOpenContext?,
        showRunScopedToolCancel: Bool = false,
        cancelActiveToolsAction: (() -> Void)? = nil,
        subtitleAccessory: AnyView? = nil
    ) {
        self.item = item
        self.title = title
        self.subtitle = subtitle
        self.oracleOpenContext = oracleOpenContext
        self.showRunScopedToolCancel = showRunScopedToolCancel
        self.cancelActiveToolsAction = cancelActiveToolsAction
        self.subtitleAccessory = subtitleAccessory
    }

    private var status: ToolCardStatus {
        ToolCallCardStateResolver.status(for: item)
    }

    /// Whether this card should show a cancel button in the header.
    /// Only for running RepoPrompt MCP tools when cancel context is available.
    private var showsCancelButton: Bool {
        status == .running
            && showRunScopedToolCancel
            && cancelActiveToolsAction != nil
            && MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(item.toolName)
    }

    private var headerTrailingView: AnyView? {
        guard showsCancelButton, let cancelActiveToolsAction else { return nil }
        return AnyView(ToolCardCancelButton(action: cancelActiveToolsAction))
    }

    private var oracleAction: (() -> Void)? {
        let userInfo = oracleToolCallPopoverUserInfo(item: item, openContext: oracleOpenContext)
        return agentOraclePopoverAction(userInfo: userInfo)
    }

    private var hasInspectableArgs: Bool {
        if let args = item.toolArgsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !args.isEmpty {
            return true
        }
        return !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var formattedArgsText: String {
        let raw = item.toolArgsJSON?.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = (raw?.isEmpty == false ? raw! : item.text).trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = source.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data),
           let prettyData = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let pretty = String(data: prettyData, encoding: .utf8)
        {
            return pretty
        }
        return source
    }

    var body: some View {
        if let oracleAction, subtitleAccessory == nil {
            StaticToolCardContainer(
                iconName: toolIcon(for: item.toolName),
                iconColor: ToolCardAccentResolver.color(for: item.toolName),
                title: title,
                subtitle: subtitle,
                status: status,
                timestamp: item.timestamp,
                showsTimestamp: !showsCancelButton,
                headerTrailingView: headerTrailingView,
                headerInteraction: .tap(oracleAction)
            ) {
                EmptyView()
            }
        } else {
            ToolCardContainer(
                iconName: toolIcon(for: item.toolName),
                iconColor: ToolCardAccentResolver.color(for: item.toolName),
                title: title,
                subtitle: subtitle,
                subtitleAccessory: subtitleAccessory,
                status: status,
                timestamp: item.timestamp,
                showsTimestamp: !showsCancelButton,
                headerTrailingView: headerTrailingView,
                isExpandable: hasInspectableArgs,
                isExpanded: $isExpanded
            ) {
                ToolScrollableMarkdownTextView(text: formattedArgsText, maxHeight: 220)
            }
        }
    }
}
