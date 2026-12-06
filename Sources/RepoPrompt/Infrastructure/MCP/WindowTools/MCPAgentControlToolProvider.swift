import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptShared

@MainActor
final class MCPAgentControlToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .agentControl

    private let runtime: MCPAppToolBinder
    private let dependencies: MCPAppPhysicalCapabilityAdapters.Execution

    init(runtime: MCPAppToolBinder, execution: MCPAppPhysicalCapabilityAdapters.Execution) {
        self.runtime = runtime
        dependencies = execution
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.agentExplore, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeAgentExplore(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.agentRun, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeAgentRun(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.agentManage, freshnessPolicy: .providerManaged) { [dependencies] _, args in
                try await dependencies.executeAgentManage(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.agentSessionLink, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeAgentSessionLink(args)
            },
            runtime.canonicalTool(name: MCPWindowToolName.becomeOverseer, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeBecomeOverseer(args)
            }
        ]
    }
}
