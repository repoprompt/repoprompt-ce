import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// An unsatisfied prerequisite rejects discovery without rolling back earlier selection or binding effects.
enum MCPContextBuilderSelectionPrerequisiteError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case deferred
    case invalidated

    var description: String {
        switch self {
        case .deferred:
            "context_builder_selection_prerequisite_deferred: Context Builder discovery was not started because its selection prerequisite was deferred."
        case .invalidated:
            "context_builder_selection_prerequisite_invalidated: Context Builder discovery was not started because its selection prerequisite was invalidated."
        }
    }

    var errorDescription: String? {
        description
    }
}

@MainActor
final class MCPContextBuilderToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .contextBuilder

    private let runtime: MCPAppToolBinder
    typealias Execute = @MainActor @Sendable (MCPContextBuilderRequest, [String: Value], ToolInvocationContext) async throws -> Value
    let execute: Execute

    init(runtime: MCPAppToolBinder, execute: @escaping Execute) {
        self.runtime = runtime
        self.execute = execute
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.contextBuilder, freshnessPolicy: .providerManaged) { [execute] invocation, args in
                try await execute(MCPContextBuilderRequest(args), args, invocation.context)
            }
        ]
    }
}
