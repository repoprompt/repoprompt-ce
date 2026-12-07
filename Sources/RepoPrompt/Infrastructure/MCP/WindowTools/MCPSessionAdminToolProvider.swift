import Foundation
import MCP
import RepoPromptDomainRuntime

/// Builds the agent-only `session_admin` window tool.
///
/// The canonical description and schema come from `MCPDomainCanonicalToolDefinitions`
/// (`MCPDomainSessionAdminToolDefinition`). Advertisement is gated live in `ServerNetworkManager`,
/// and the service re-resolves the exact caller on every call.
@MainActor
final class MCPSessionAdminToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .agentControl

    private let runtime: MCPAppToolBinder
    private let dependencies: MCPAppPhysicalCapabilityAdapters.Execution

    init(runtime: MCPAppToolBinder, execution: MCPAppPhysicalCapabilityAdapters.Execution) {
        self.runtime = runtime
        dependencies = execution
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.sessionAdmin, freshnessPolicy: .none) { [dependencies] _, args in
                try await dependencies.executeSessionAdmin(args)
            }
        ]
    }
}
