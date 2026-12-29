import Foundation
import RepoPromptAIContracts
@testable import RepoPromptDomainRuntime
import XCTest

final class MCPClientToolPolicyAdaptersTests: XCTestCase {
    func testAgentModeDiscoverAndGatedToolPoliciesMatchCanonicalCatalog() {
        XCTAssertEqual(
            AgentModeMCPToolPolicy.grantedTools(forAgent: .codexExec),
            AgentModeMCPToolPolicy.codexNativeGrantedTools
        )
        XCTAssertEqual(
            AgentModeMCPToolPolicy.grantedTools(forAgent: .claudeCode),
            AgentModeMCPToolPolicy.claudeNativeGrantedTools
        )
        XCTAssertEqual(
            AgentModeMCPToolPolicy.grantedTools(forAgent: .openCode),
            AgentModeMCPToolPolicy.openCodeGrantedTools
        )
        XCTAssertEqual(
            AgentModeMCPToolPolicy.grantedTools(forAgent: .devin),
            AgentModeMCPToolPolicy.grantedTools
        )
        XCTAssertFalse(DiscoverMCPToolPolicy.grantedTools.isEmpty)
        XCTAssertFalse(MCPPolicyGatedTools.names.isEmpty)
    }
}
