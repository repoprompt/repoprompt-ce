import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared
import SwiftUI

public typealias AgentWorkflow = RepoPromptAgentRuntime.AgentWorkflow
public typealias AgentWorkflowDefinition = RepoPromptAgentRuntime.AgentWorkflowDefinition

extension AgentWorkflow {
    var accentColor: Color {
        Color(hex: accentColorHex) ?? .secondary
    }

    /// Workflow metadata for suggested task-label affinity.
    /// `agent_run.start` itself defaults omitted `model_id` to the Pair role.
    var defaultTaskLabelKind: AgentModelCatalog.TaskLabelKind? {
        switch self {
        case .build: .engineer
        case .refactor: .engineer
        case .review: .design
        case .investigate: .design
        case .oracleExport: .explore
        case .orchestrate: .pair
        case .optimize: .pair
        case .deepPlan: .pair
        }
    }
}

public extension AgentWorkflowDefinition {
    /// Accent color resolved from hex string or built-in enum color.
    var accentColor: Color {
        if let builtIn = builtInWorkflow {
            return builtIn.accentColor
        }
        if let hex = accentColorHex {
            return Color(hex: hex) ?? .secondary
        }
        return .secondary
    }
}

// MARK: - Color hex helper

extension Color {
    /// Parses a hex color string (e.g. "#3B82F6" or "3B82F6") into a Color.
    init?(hex: String) {
        var hexSanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if hexSanitized.hasPrefix("#") { hexSanitized.removeFirst() }
        guard hexSanitized.count == 6, let rgb = UInt64(hexSanitized, radix: 16) else { return nil }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

extension AgentWorkflowAvailability.SessionPolicy {
    init(taskLabelKind: AgentModelCatalog.TaskLabelKind?, isParented: Bool, isMCPControlled: Bool) {
        self.init(
            role: AgentModeMCPToolAdvertisementPolicy.domainRole(taskLabelKind),
            isParented: isParented,
            allowsAgentExternalControlTools: isMCPControlled && !isParented
        )
    }
}

extension MCPRouteToolSupport {
    @MainActor
    func workflowHousekeeping(enabled: Bool) -> RepoPromptWorkflowPrompts.Housekeeping {
        AgentWorkflowAvailability.housekeeping(
            routeToolSupport: self,
            disabledToolNames: ToolAvailabilityStore.shared.effectiveDisabledTools,
            enabled: enabled && ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }
}

extension AgentWorkflowAvailability {
    @MainActor
    static func require(_ workflow: AgentWorkflowDefinition?, routeToolSupport: MCPRouteToolSupport, sessionPolicy: SessionPolicy = .init()) throws {
        if case let .unavailable(reason) = current(workflow, routeToolSupport: routeToolSupport, sessionPolicy: sessionPolicy) {
            throw reason
        }
    }

    @MainActor
    static func current(_ workflow: AgentWorkflowDefinition?, routeToolSupport: MCPRouteToolSupport = MCPIndependentHostCapabilities.independentRouteToolSupport, sessionPolicy: SessionPolicy = .init()) -> Self {
        _ = ToolAvailabilityStore.shared.globalMCPEnabledRevision
        return evaluate(
            workflow?.builtInWorkflow,
            routeToolSupport: routeToolSupport, sessionPolicy: sessionPolicy,
            disabledToolNames: ToolAvailabilityStore.shared.effectiveDisabledTools,
            isMCPEnabled: ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }
}
