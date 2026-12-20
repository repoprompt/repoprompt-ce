import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptMCPToolOutput

/// MCP parsing and app-store resolution extensions for `AgentWorkflowReference`.
extension AgentWorkflowReference {
    /// Parses the pair, or returns `nil` when the caller named no workflow.
    static func parse(args: [String: Value]) throws -> AgentWorkflowReference? {
        let workflowID = AgentMCPToolHelpers.normalizedString(args["workflow_id"])
        let workflowName = AgentMCPToolHelpers.normalizedString(args["workflow_name"])
        if workflowID != nil, workflowName != nil {
            throw MCPError.invalidParams("Specify either workflow_id or workflow_name, not both.")
        }
        if let workflowID { return .id(workflowID) }
        if let workflowName { return .name(workflowName) }
        return nil
    }

    static func isPresent(in args: [String: Value]) -> Bool {
        args["workflow_id"] != nil || args["workflow_name"] != nil
    }

    /// Join the initial catalog scan before target authorization or reservation.
    /// This does not resolve the selector or probe a workflow's existence.
    @MainActor
    static func prepareCatalog() async throws {
        await AgentWorkflowStore.shared.waitForRefresh()
        try Task.checkCancellation()
    }

    /// agent_run has no delivery ledger and can resolve both arguments together.
    @MainActor
    static func resolve(args: [String: Value]) throws -> AgentWorkflowDefinition? {
        guard let reference = try parse(args: args) else { return nil }
        guard let workflow = reference.resolved() else {
            throw MCPError.invalidParams(reference.notFoundMessage)
        }
        return workflow
    }

    /// The live definition, or `nil` when nothing currently answers to this reference.
    ///
    /// Non-throwing so a caller that must unwind its own state first — a reserved send, say — can do
    /// that before deciding how to report the failure. `notFoundMessage` keeps that report identical
    /// to the one `agent_run` produces.
    @MainActor
    func resolved() -> AgentWorkflowDefinition? {
        AgentWorkflowStore.shared.resolveWorkflowReference(reference)
    }
}
