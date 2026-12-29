import RepoPromptAIContracts
@testable import RepoPromptDomainRuntime
import XCTest

final class MCPClientToolPolicyAdaptersTests: XCTestCase {
    func testProviderProfilesAndGrantsMatchCanonicalEngineerPolicies() {
        let profiles: [AgentProviderKind: MCPClientToolPolicyProfile] = [
            .claudeCode: .agentModeClaudeEngineer,
            .claudeCodeGLM: .agentModeClaudeEngineer,
            .kimiCode: .agentModeClaudeEngineer,
            .customClaudeCompatible: .agentModeClaudeEngineer,
            .codexExec: .agentModeCodexEngineer,
            .openCode: .agentModeOpenCodeEngineer,
            .antigravity: .agentModeOpenCodeEngineer,
            .cursor: .agentModeCursorEngineer,
            .grokBuild: .agentModeGrokBuildEngineer,
            .devin: .agentModeGenericEngineer
        ]
        XCTAssertEqual(Set(profiles.keys), Set(AgentProviderKind.allCases))
        for (agent, expected) in profiles {
            // The native policies currently grant identical sets. Check identity as well.
            XCTAssertEqual(AgentModeMCPToolPolicy.profile(forAgent: agent), expected, agent.rawValue)
            let policy = MCPClientToolPolicyCatalog.classification(for: expected)
            let grants = AgentModeMCPToolPolicy.grantedTools(forAgent: agent)
            XCTAssertEqual(grants, MCPDomainToolCatalog.toolNames(for: policy.grantedCapabilities), agent.rawValue)
            XCTAssertEqual(AgentModeMCPToolPolicy.restrictedTools, MCPDomainToolCatalog.toolNames(for: policy.restrictedCapabilities))
            XCTAssertEqual(grants.contains(MCPWindowToolName.shareThoughts), agent == .devin, agent.rawValue)
            XCTAssertFalse(grants.contains(MCPWindowToolName.agentSessionLink), agent.rawValue)
            XCTAssertFalse(grants.contains(MCPWindowToolName.sessionAdmin), agent.rawValue)
        }
    }

    func testDiscoveryAndConnectionScopedToolsRespectGrantBoundaries() {
        let policy = MCPClientToolPolicyCatalog.classification(for: .discovery)
        XCTAssertEqual(DiscoverMCPToolPolicy.grantedTools, MCPDomainToolCatalog.toolNames(for: policy.grantedCapabilities))
        XCTAssertEqual(DiscoverMCPToolPolicy.restrictedTools, MCPDomainToolCatalog.toolNames(for: policy.restrictedCapabilities))
        XCTAssertEqual(DiscoverMCPToolPolicy.grantedTools, [MCPWindowToolName.askUser])
        XCTAssertTrue(DiscoverMCPToolPolicy.restrictedTools.contains(MCPGlobalToolName.bindContext))
        let gated = MCPClientToolPolicyCatalog.policyGatedToolNames
        XCTAssertTrue(gated.contains(MCPWindowToolName.agentSessionLink))
        XCTAssertTrue(gated.contains(MCPWindowToolName.sessionAdmin))
        XCTAssertFalse(gated.contains(MCPWindowToolName.readFile))
    }
}
