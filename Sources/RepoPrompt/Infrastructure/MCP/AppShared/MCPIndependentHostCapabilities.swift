import RepoPromptDomainRuntime

enum MCPIndependentHostCapabilities {
    enum HostTool: String, CaseIterable {
        case contextBuilder = "context_builder"
        case git
        case askOracle = "ask_oracle"
        case oracleChatLog = "oracle_chat_log"
        case fileActions = "file_actions"
        case applyEdits = "apply_edits"
        case askUser = "ask_user"
        case agentSelf = "self_compact"
        case selfNoop = "self_noop"
        case selfConfigureWake = "self_configure_wake"
        case setStatus = "set_status"
        case agentSessionLink = "agent_session_link"
        case becomeOverseer = "become_overseer"
        case agentManage = "agent_manage"
        case agentRun = "agent_run"
        case manageWorktree = "manage_worktree"
        case sessionAdmin = "session_admin"
        case manageSelection = "manage_selection"
    }

    enum HostAgentManageOperation: String, CaseIterable {
        case listAgents = "list_agents"
        case listWorkflows = "list_workflows"
    }

    static let hostTools = Set(HostTool.allCases.map(\.rawValue))
    static let fileTools = MCPFileReadResources.contentToolNames.union(MCPFileReadResources.toolNames)
    static let independentRouteToolSupport = MCPRouteToolSupport.restricted(
        supportedToolNames: hostTools.union(fileTools).union([MCPWindowToolName.history]),
        projections: [
            HostTool.fileActions.rawValue: .init(operations: ["create", "move", "delete"]),
            HostTool.sessionAdmin.rawValue: .init(
                operations: MCPDomainSessionAdminToolDefinition.independentOperations
            ),
            HostTool.agentManage.rawValue: .init(operations: Set(HostAgentManageOperation.allCases.map(\.rawValue)), allowedParameters: ["op", "roles_only"])
        ],
        contextBuilderCapabilities: .init(responseTypes: [.clarify, .plan, .question, .review], supportsExport: true)
    )
}
