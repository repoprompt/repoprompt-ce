import RepoPromptAIContracts

/// Map provider identities to the canonical engineer profiles. Connection-specific
/// grants such as live session links are applied separately by the caller.
package enum AgentModeMCPToolPolicy {
    package static let restrictedTools = MCPDomainToolCatalog.toolNames(
        for: MCPClientToolPolicyCatalog.agentModeRestrictedCapabilities
    )

    private static let grants = MCPClientToolPolicyCatalog.classifications.mapValues {
        MCPDomainToolCatalog.toolNames(for: $0.grantedCapabilities)
    }

    static func profile(forAgent agent: AgentProviderKind) -> MCPClientToolPolicyProfile {
        switch agent {
        case .codexExec:
            .agentModeCodexEngineer
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            .agentModeClaudeEngineer
        case .openCode, .antigravity:
            .agentModeOpenCodeEngineer
        case .cursor:
            .agentModeCursorEngineer
        case .grokBuild:
            .agentModeGrokBuildEngineer
        case .devin:
            .agentModeGenericEngineer
        }
    }

    package static func grantedTools(forAgent agent: AgentProviderKind) -> Set<String> {
        let profile = profile(forAgent: agent)
        guard let tools = grants[profile] else {
            preconditionFailure("Missing MCP grants for \(profile.rawValue)")
        }
        return tools
    }
}

/// Tool names used when Context Builder starts a discovery run.
package enum DiscoverMCPToolPolicy {
    private static let policy = MCPClientToolPolicyCatalog.classification(for: .discovery)
    package static let restrictedTools = MCPDomainToolCatalog.toolNames(for: policy.restrictedCapabilities)
    package static let grantedTools = MCPDomainToolCatalog.toolNames(for: policy.grantedCapabilities)
}
