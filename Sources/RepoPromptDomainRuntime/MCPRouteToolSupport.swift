import Foundation
import MCP
import RepoPromptShared

/// The implementations on a route. Permissions and call admission are evaluated independently.
package enum MCPRouteToolSupport: Hashable, Sendable {
    package struct ContextBuilderCapabilities: Hashable, Sendable {
        package let responseTypes: Set<RepoPromptContextBuilderResponseType>
        package let supportsExport: Bool

        package init(responseTypes: Set<RepoPromptContextBuilderResponseType>, supportsExport: Bool) {
            self.responseTypes = responseTypes
            self.supportsExport = supportsExport
        }
    }

    package struct ToolProjection: Hashable, Sendable {
        /// Canonical operation names from the tool catalog. Nil preserves the tool's operations.
        package let operations: Set<String>?
        package let allowedParameters: Set<String>?

        package init(operations: Set<String>? = nil, allowedParameters: Set<String>? = nil) {
            self.operations = operations
            self.allowedParameters = allowedParameters
        }
    }

    case unrestricted
    case none
    case restricted(
        supportedToolNames: Set<String>,
        projections: [String: ToolProjection] = [:],
        contextBuilderCapabilities: ContextBuilderCapabilities = .init(responseTypes: [], supportsExport: false)
    )

    package func supports(toolName: String) -> Bool {
        switch self {
        case .unrestricted: true
        case .none: false
        case let .restricted(names, _, _): names.contains(toolName)
        }
    }

    package func supports(toolName: String, operation: String?) -> Bool {
        guard supports(toolName: toolName) else { return false }
        guard let operations = projectionKey(for: toolName)?.operations else { return true }
        let identity = MCPDomainToolCatalog.operationIdentity(for: toolName, input: operation.map(MCPDomainToolOperationInput.value) ?? .missing)
        return operations.contains(identity.normalizedOperation)
    }

    package func projectionKey(for name: String) -> ToolProjection? {
        guard case let .restricted(_, projections, _) = self else { return nil }
        return projections[name]
    }

    package func supports(_ requirement: RepoPromptBuiltInAgentWorkflow.Requirement) -> Bool {
        guard supports(toolName: requirement.toolName) else { return false }
        switch requirement {
        case let .contextBuilder(types, export):
            guard case let .restricted(_, _, builder) = self else { return true }
            return types.isSubset(of: builder.responseTypes) && (!export || builder.supportsExport)
        case .askOracle: return supports(toolName: requirement.toolName, operation: "send")
        case .askUser, .readFile, .fileTree, .applyEdits: return true
        case let .git(ops), let .agentRun(ops), let .agentManage(ops), let .fileActions(ops), let .prompt(ops), let .manageSelection(ops):
            return ops.allSatisfy { supports(toolName: requirement.toolName, operation: $0) }
        }
    }

    package func project(_ definition: MCPDomainToolDefinition) -> MCPDomainToolDefinition {
        let name = definition.name
        guard let projection = projectionKey(for: name),
              case var .object(schema) = definition.inputSchema,
              case var .object(properties)? = schema["properties"] else { return definition }
        if name == MCPWindowToolName.sessionAdmin, projection.allowedParameters == nil,
           projection.operations == MCPDomainSessionAdminToolDefinition.independentOperations {
            return MCPDomainSessionAdminToolDefinition.withoutWorkspaceOpen(definition)
        }
        let canonicalParameters = properties.keys
        if let parameters = projection.allowedParameters {
            properties = properties.filter { parameters.contains($0.key) }
        }
        if projection.operations == nil, properties.keys == canonicalParameters { return definition }
        var description = "Available parameters: " + properties.keys.sorted().joined(separator: ", ") + "."
        var required = schema["required"]?.arrayValue ?? []
        if projection.operations != nil, let key = MCPDomainToolCatalog.operationArgumentKey(for: name),
           case var .object(field)? = properties[key], let operations = field["enum"]?.arrayValue {
            let offered = operations.compactMap(\.stringValue).filter { supports(toolName: name, operation: $0) }
            if offered.count == operations.count, properties.keys == canonicalParameters { return definition }
            description = "Available operations: " + offered.joined(separator: ", ") + "."
            field["enum"] = .array(offered.map(Value.string))
            field["description"] = .string(description)
            if !supports(toolName: name, operation: nil) {
                field.removeValue(forKey: "default")
                if !required.contains(.string(key)) { required.append(.string(key)) }
            }
            properties[key] = .object(field)
            // The canonical cleanup action is intentionally enum-only, so it has no description tag.
            if name == MCPWindowToolName.agentManage, !offered.contains("cleanup_subagents") {
                properties.removeValue(forKey: "action")
            }
            for (parameter, value) in properties {
                guard case var .object(field) = value, let text = field["description"]?.stringValue,
                      text.first == "[", let end = text.firstIndex(of: "]") else { continue }
                let tags = text[..<end].dropFirst().split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { supports(toolName: name, operation: $0) }
                if tags.isEmpty {
                    properties.removeValue(forKey: parameter)
                } else {
                    field["description"] = .string("[\(tags.joined(separator: ", "))]" + text[text.index(after: end)...])
                    properties[parameter] = .object(field)
                }
            }
        }
        schema["properties"] = .object(properties)
        schema["description"] = .string(description)
        if !required.isEmpty {
            schema["required"] = .array(required.filter { properties[$0.stringValue ?? ""] != nil })
        }
        if name == MCPWindowToolName.agentManage {
            if supports(toolName: name, operation: "list_agents") {
                description += " Use list_agents for task_labels and model IDs."
                if properties["roles_only"] != nil { description += " Use roles_only for the role mapping." }
            }
            if supports(toolName: name, operation: "list_workflows") {
                description += " Use list_workflows to discover workflows available in this session."
            }
        }
        return .init(
            name: definition.name, description: description, inputSchema: .object(schema),
            annotations: definition.annotations, isEnabledByDefault: definition.isEnabledByDefault
        )
    }
}
