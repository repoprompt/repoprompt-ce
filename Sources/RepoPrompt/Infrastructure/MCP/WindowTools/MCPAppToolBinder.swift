import Foundation
import JSONSchema
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptWorkspaceContext

enum MCPToolFreshnessPolicy {
    case none
    case rootScope(WorkspaceLookupRootScope)
    case providerManaged
    case allLoadedAggressive
}

@MainActor
final class MCPAppToolBinder {
    typealias ProviderImplementation = @Sendable (MCPAppToolInvocation, [String: Value]) async throws -> Value
    typealias ExecuteTool = @Sendable (
        _ name: String,
        _ freshnessPolicy: MCPToolFreshnessPolicy,
        _ arguments: [String: Value],
        _ implementation: @escaping ProviderImplementation
    ) async throws -> Value

    private let windowID: Int
    private let executeTool: ExecuteTool

    init(windowID: Int, executeTool: @escaping ExecuteTool) {
        self.windowID = windowID
        self.executeTool = executeTool
    }

    func tool(
        name: String,
        freshnessPolicy: MCPToolFreshnessPolicy,
        description: String,
        annotations: MCP.Tool.Annotations = .init(),
        inputSchema: JSONSchema,
        isEnabledByDefault: Bool = true,
        implementation: @escaping ProviderImplementation
    ) -> Tool {
        Tool(
            name: name,
            description: description,
            inputSchema: inputSchema,
            annotations: annotations,
            isEnabledByDefault: isEnabledByDefault,
            // A captured registration retains its exact invocation executor, not the catalog
            // wrapper's liveness. The executor still validates its original route at dispatch.
            returnsValue: { [executeTool] args in
                try await executeTool(name, freshnessPolicy, args, implementation)
            }
        )
    }

    func canonicalTool(
        name: String,
        freshnessPolicy: MCPToolFreshnessPolicy,
        implementation: @escaping ProviderImplementation
    ) -> Tool {
        let (definition, schema) = MCPCanonicalToolSchemaCache.canonicalDefinitionAndSchema(named: name)
        return tool(
            name: definition.name,
            freshnessPolicy: freshnessPolicy,
            description: definition.description,
            annotations: definition.annotations.mcpAnnotations,
            inputSchema: schema,
            isEnabledByDefault: definition.isEnabledByDefault,
            implementation: implementation
        )
    }

    func context(for toolName: String, invocationContext: ToolInvocationContext) -> MCPAppToolInvocation {
        MCPAppToolInvocation(toolName: toolName, windowID: windowID, context: invocationContext)
    }
}
