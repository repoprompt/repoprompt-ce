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

/// Where a window tool's own effects begin. Everything before that point is route validation,
/// registration and actor hops that an expired call may abandon without severing its connection.
enum MCPToolEffectBoundary {
    /// Entering the implementation counts as taking effect.
    case implementation
    /// The implementation calls `MCPToolEffectAdmission.claimCurrent()` before its first effect.
    case claimedByImplementation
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
        effectBoundary: MCPToolEffectBoundary = .implementation,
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
                // No suspension separates host entry from this line, and the only path to the
                // implementation is the closure below, so the deferred boundary cannot be skipped.
                MCPToolEffectAdmission.current?.deferToClaim()
                return try await executeTool(name, freshnessPolicy, args) { invocation, args in
                    if case .implementation = effectBoundary {
                        try MCPToolEffectAdmission.claimCurrent()
                    }
                    return try await implementation(invocation, args)
                }
            }
        )
    }

    func canonicalTool(
        name: String,
        freshnessPolicy: MCPToolFreshnessPolicy,
        effectBoundary: MCPToolEffectBoundary = .implementation,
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
            effectBoundary: effectBoundary,
            implementation: implementation
        )
    }

    func context(for toolName: String, invocationContext: ToolInvocationContext) -> MCPAppToolInvocation {
        MCPAppToolInvocation(toolName: toolName, windowID: windowID, context: invocationContext)
    }
}
