import RepoPromptShared

package enum AgentWorkflowAvailability: Equatable {
    case available
    case unavailable(Reason)

    package enum Reason: Error, Equatable {
        case mcpDisabled
        case disabledTools([String])
        case missingRouteCapabilities([String])

        package var message: String {
            switch self {
            case .mcpDisabled:
                "MCP is disabled."
            case let .disabledTools(names):
                "Disabled in MCP Tool Settings: " + names.joined(separator: ", ") + "."
            case let .missingRouteCapabilities(names):
                "This Agent session lacks the required capabilities for " + names.joined(separator: ", ") + "."
            }
        }
    }

    // swiftformat:disable:next redundantSendable
    package struct SessionPolicy: Sendable {
        package var role: MCPClientTaskRole
        package var isParented: Bool
        package var allowsAgentExternalControlTools: Bool

        package init(role: MCPClientTaskRole = .direct, isParented: Bool = false, allowsAgentExternalControlTools: Bool = false) {
            self.role = role
            self.isParented = isParented
            self.allowsAgentExternalControlTools = allowsAgentExternalControlTools
        }

        func allows(_ requirement: RepoPromptBuiltInAgentWorkflow.Requirement) -> Bool {
            if isParented, case let .agentRun(operations) = requirement, operations.contains("start") { return false }
            return MCPClientToolPolicyCatalog.shouldAdvertise(
                toolName: requirement.toolName, role: role, allowsAgentExternalControlTools: allowsAgentExternalControlTools
            )
        }
    }

    package static func housekeeping(
        routeToolSupport: MCPRouteToolSupport,
        sessionPolicy: SessionPolicy = .init(),
        disabledToolNames: Set<String>,
        enabled: Bool
    ) -> RepoPromptWorkflowPrompts.Housekeeping {
        func isAvailable(_ requirement: RepoPromptBuiltInAgentWorkflow.Requirement) -> Bool {
            routeToolSupport.supports(requirement)
                && sessionPolicy.allows(requirement)
                && !disabledToolNames.contains(requirement.toolName)
        }
        return .init(
            enabled: enabled,
            sessionCleanupAvailable: isAvailable(.agentManage(["cleanup_sessions", "list_sessions"])),
            fileDeletionAvailable: isAvailable(.fileActions(["delete"]))
        )
    }

    package static func evaluate(
        _ builtIn: RepoPromptBuiltInAgentWorkflow?,
        routeToolSupport: MCPRouteToolSupport,
        sessionPolicy: SessionPolicy = .init(),
        disabledToolNames: Set<String>,
        isMCPEnabled: Bool
    ) -> Self {
        guard let builtIn else { return .available }
        guard isMCPEnabled else { return .unavailable(.mcpDisabled) }
        let requirements = builtIn.requirements
        let missing = requirements.filter { !routeToolSupport.supports($0) || !sessionPolicy.allows($0) }.map(\.toolName)
        if !missing.isEmpty { return .unavailable(.missingRouteCapabilities(missing)) }
        let disabled = requirements.map(\.toolName).filter(disabledToolNames.contains)
        return disabled.isEmpty ? .available : .unavailable(.disabledTools(disabled))
    }
}
