import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Effective outbound-oversight eligibility, derived from the canonical tool policy catalog rather
/// than assumed.
package enum AgentSessionLinkToolPolicy {
    /// Maps an Agent Mode task label onto the canonical MCP client role.
    package static func role(for taskLabelKind: AgentTaskLabelKind?) -> MCPClientTaskRole {
        switch taskLabelKind {
        case .explore:
            .explore
        case .engineer, .pair, .design:
            .engineer
        case nil:
            .direct
        }
    }

    /// Whether the canonical role policy permits outbound monitoring for this role.
    package static func allowsOutboundMonitoring(taskLabelKind: AgentTaskLabelKind?) -> Bool {
        MCPClientToolPolicyCatalog.shouldAdvertise(
            toolName: MCPWindowToolName.agentSessionLink,
            role: role(for: taskLabelKind),
            allowsAgentExternalControlTools: false
        )
    }
}
