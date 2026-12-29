import Foundation
import RepoPromptAIContracts

/// Provider-kind adapter over the canonical domain-runtime client policy.
package enum AgentModeMCPToolPolicy {
    package static let restrictedCapabilities = MCPClientToolPolicyCatalog.agentModeRestrictedCapabilities
    package static let restrictedTools = MCPDomainToolCatalog.toolNames(for: restrictedCapabilities)

    package static let grantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .agentModeGenericEngineer)
        .grantedCapabilities
    package static let grantedTools = MCPDomainToolCatalog.toolNames(for: grantedCapabilities)

    package static let claudeNativeGrantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .agentModeClaudeEngineer)
        .grantedCapabilities
    package static let claudeNativeGrantedTools = MCPDomainToolCatalog.toolNames(for: claudeNativeGrantedCapabilities)

    package static let codexNativeGrantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .agentModeCodexEngineer)
        .grantedCapabilities
    package static let codexNativeGrantedTools = MCPDomainToolCatalog.toolNames(for: codexNativeGrantedCapabilities)

    package static let openCodeGrantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .agentModeOpenCodeEngineer)
        .grantedCapabilities
    package static let openCodeGrantedTools = MCPDomainToolCatalog.toolNames(for: openCodeGrantedCapabilities)

    package static let cursorGrantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .agentModeCursorEngineer)
        .grantedCapabilities
    package static let cursorGrantedTools = MCPDomainToolCatalog.toolNames(for: cursorGrantedCapabilities)

    package static let grokBuildGrantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .agentModeGrokBuildEngineer)
        .grantedCapabilities
    package static let grokBuildGrantedTools = MCPDomainToolCatalog.toolNames(for: grokBuildGrantedCapabilities)

    package static func grantedTools(forAgent agent: AgentProviderKind) -> Set<String> {
        switch agent {
        case .codexExec:
            codexNativeGrantedTools
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            claudeNativeGrantedTools
        case .openCode, .antigravity:
            openCodeGrantedTools
        case .cursor:
            cursorGrantedTools
        case .grokBuild:
            grokBuildGrantedTools
        case .devin:
            grantedTools
        }
    }
}

/// Compatibility policy for Context Builder discovery runs.
package enum DiscoverMCPToolPolicy {
    package static let restrictedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .discovery)
        .restrictedCapabilities
    package static let restrictedTools = MCPDomainToolCatalog.toolNames(for: restrictedCapabilities)
    package static let grantedCapabilities = MCPClientToolPolicyCatalog
        .classification(for: .discovery)
        .grantedCapabilities
    package static let grantedTools = MCPDomainToolCatalog.toolNames(for: grantedCapabilities)
}

/// Compatibility policy for tools requiring an explicit per-connection grant.
package enum MCPPolicyGatedTools {
    package static let names = MCPClientToolPolicyCatalog.policyGatedToolNames
}
