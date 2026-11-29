import RepoPromptDomainRuntime

/// App compatibility names for the canonical domain-runtime capability catalog.
typealias MCPToolCapability = RepoPromptDomainRuntime.MCPToolCapability
typealias MCPToolCapabilities = RepoPromptDomainRuntime.MCPDomainToolCatalog

extension MCPToolCapabilities {
    /// Whether an execution of `toolName` may be indexed under its caller's run ID.
    ///
    /// The per-run idle waiter should observe tools executed *by* the active run. External
    /// control-plane calls (`agent_run` / `agent_manage` / `agent_explore`) may intentionally
    /// steer that same run from outside it; tracking them as run-owned tools can deadlock
    /// steering behind its own MCP request. Agent-run wait ownership is tracked separately
    /// by `beginAgentRunWaitScope` / `endAgentRunWaitScope`. Every route kind (physical window
    /// and independent Agent session) must apply this same predicate.
    static func registersRunOwnedToolExecution(toolName: String) -> Bool {
        let capabilities = capabilities(for: toolName)
        return !capabilities.contains(.agentExternalControl)
            && !capabilities.contains(.agentExploreControl)
    }
}
