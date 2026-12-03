//
//  MCPPromptRegistry.swift
//  RepoPrompt
//
//  Registry of MCP prompt templates exposed via prompts/list and prompts/get.
//  These are workflow prompts that coding agents can invoke to get structured
//  guidance for common tasks like building features or investigating systems.
//

import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptShared

/// Registry for MCP prompt templates.
/// Exposes RepoPrompt's built-in workflow prompts (rp-build, rp-investigate)
/// via the MCP prompts/list and prompts/get protocol methods.
enum MCPPromptRegistry {
    struct AgentContext {
        let support: MCPRouteToolSupport
        let sessionPolicy: AgentWorkflowAvailability.SessionPolicy
        let disabledTools: Set<String>
        let mcpEnabled: Bool

        func allows(_ descriptor: WorkflowPromptDescriptor) -> Bool {
            AgentWorkflowAvailability.evaluate(
                RepoPromptBuiltInAgentWorkflow(rawValue: descriptor.id.rawValue),
                routeToolSupport: support, sessionPolicy: sessionPolicy,
                disabledToolNames: disabledTools, isMCPEnabled: mcpEnabled
            ) == .available
        }
    }

    static func listPrompts(agent: AgentContext? = nil) -> [Prompt] {
        WorkflowPromptCatalog.mcpPromptDescriptors.compactMap { descriptor in
            guard agent?.allows(descriptor) != false else { return nil }
            return Prompt(
                name: descriptor.name, description: descriptor.description,
                arguments: descriptor.arguments.map { .init(name: $0.name, description: $0.description, required: $0.required) }
            )
        }
    }

    /// Gets a specific prompt with argument substitution for prompts/get.
    /// - Parameters:
    ///   - name: The prompt name to retrieve
    ///   - arguments: Optional arguments to substitute into the template
    /// - Returns: The prompt result with rendered messages
    /// - Throws: MCPError if the prompt is not found
    static func getPrompt(named name: String, arguments: [String: Value]?, agent: AgentContext? = nil) throws -> GetPrompt.Result {
        guard let definition = WorkflowPromptCatalog.mcpPromptDescriptors.first(where: { $0.name == name }), agent?.allows(definition) != false else {
            throw MCPError.invalidParams("Unknown prompt: \(name)")
        }

        let resolvedArgs = resolveArgumentsText(from: arguments, definition: definition)
        let template: String
        if let agent, RepoPromptBuiltInAgentWorkflow(rawValue: definition.id.rawValue) != nil {
            let housekeeping = AgentWorkflowAvailability.housekeeping(
                routeToolSupport: agent.support, sessionPolicy: agent.sessionPolicy,
                disabledToolNames: agent.disabledTools, enabled: agent.mcpEnabled
            )
            template = RepoPromptWorkflowPrompts.render(id: definition.id, variant: .agent, housekeeping: housekeeping)
        } else {
            template = RepoPromptWorkflowPrompts.render(id: definition.id, variant: .mcp)
        }
        let renderedContent = template.replacingOccurrences(of: "$ARGUMENTS", with: resolvedArgs)

        // Strip YAML frontmatter if present (between --- markers at the start)
        let cleanedContent = RepoPromptWorkflowPrompts.stripYAMLFrontmatter(renderedContent)

        return GetPrompt.Result(
            description: definition.description,
            messages: [
                .user(.text(text: cleanedContent))
            ]
        )
    }

    // MARK: - Private Helpers

    /// Resolves arguments to a text string for $ARGUMENTS substitution.
    /// Looks for the primary argument first (task/issue), then falls back to
    /// joining all arguments.
    private static func resolveArgumentsText(from arguments: [String: Value]?, definition: WorkflowPromptDescriptor) -> String {
        guard let arguments, !arguments.isEmpty else {
            return ""
        }

        // Try the primary argument name first (the required one)
        if let primaryArg = definition.arguments.first(where: { $0.required == true }),
           let value = arguments[primaryArg.name]
        {
            return extractStringValue(from: value)
        }

        // Fallback: try common argument names
        for key in ["task", "issue", "problem", "scope", "target", "arguments", "ARGUMENTS", "input", "query"] {
            if let value = arguments[key] {
                return extractStringValue(from: value)
            }
        }

        // Last resort: join all key-value pairs
        let sortedKeys = arguments.keys.sorted()
        let lines = sortedKeys.compactMap { key -> String? in
            guard let value = arguments[key] else { return nil }
            let stringValue = extractStringValue(from: value)
            return "\(key): \(stringValue)"
        }
        return lines.joined(separator: "\n")
    }

    /// Extracts a string value from an MCP Value.
    private static func extractStringValue(from value: Value) -> String {
        if let str = value.stringValue {
            return str
        }
        // For non-string values, use the description
        return String(describing: value)
    }
}
