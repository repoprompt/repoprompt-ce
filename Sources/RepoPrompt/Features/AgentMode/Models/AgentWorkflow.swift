import RepoPromptDomainRuntime
import RepoPromptShared
import SwiftUI

// MARK: - Agent Workflow

/// Built-in workflow templates that wrap user input with structured prompts for agent mode.
/// Each case maps to a corresponding provider-neutral RepoPrompt workflow prompt template.
public typealias AgentWorkflow = RepoPromptBuiltInAgentWorkflow

extension AgentWorkflow {
    public var displayName: String {
        metadata.displayName
    }

    var iconName: String {
        metadata.iconName
    }

    var tooltipText: String {
        metadata.tooltipText
    }

    /// Detailed description of what the workflow does, shown in the picker popover.
    var descriptionText: String {
        metadata.descriptionText
    }

    /// Compact guidance shown beside the workflow pill after the workflow is selected.
    var composerGuidanceText: String {
        switch self {
        case .build:
            "Describe your task — the agent will research, plan with oracle, and implement."
        case .review:
            "Describe what to review — the agent will surface issues across branches."
        case .refactor:
            "Describe code to clean up — the agent will analyze, plan, then dispatch agents to refactor."
        case .investigate:
            "Describe a bug or question — the agent will research and deliver a report."
        case .oracleExport:
            "Describe your task — the agent will build a rich prompt for ChatGPT."
        case .orchestrate:
            "Describe a complex task — the agent will plan, decompose, and delegate to sub-agents."
        case .optimize:
            "Describe what to optimize and how to measure it — the agent will instrument, baseline, and iterate."
        case .deepPlan:
            "Describe what you want planned — the agent will ask how involved you want to be, then research and write a polished plan."
        }
    }

    /// Stable six-digit sRGB accent shared by desktop and remote clients.
    var accentColorHex: String {
        switch self {
        case .build: "#007AFF"
        case .review: "#AF52DE"
        case .refactor: "#FF9500"
        case .investigate: "#5AC8FA"
        case .oracleExport: "#5856D6"
        case .orchestrate: "#34C759"
        case .optimize: "#FF3B30"
        case .deepPlan: "#32ADE6"
        }
    }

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

    /// Creates an `AgentWorkflowDefinition` for this built-in workflow.
    ///
    /// Built-in definitions include the full workflow prompt template, which can be
    /// large. SwiftUI empty-state views ask for workflow metadata during body/layout
    /// updates, so keep these definitions cached instead of re-rendering templates on
    /// every view pass.
    var definition: AgentWorkflowDefinition {
        Self.cachedDefinitionsByRawValue[rawValue] ?? AgentWorkflowDefinition(builtIn: self)
    }

    private static let cachedDefinitionsByRawValue: [String: AgentWorkflowDefinition] = Dictionary(
        uniqueKeysWithValues: allCases.map { workflow in
            (workflow.rawValue, AgentWorkflowDefinition(builtIn: workflow))
        }
    )

    static func builtInSections(hiddenBuiltInIDs: Set<String>) -> BuiltInSections {
        let visibleBuiltIns = displayOrder
            .filter { !hiddenBuiltInIDs.contains($0.rawValue) }
            .map(\.definition)
        let hiddenBuiltIns = displayOrder
            .filter { hiddenBuiltInIDs.contains($0.rawValue) }
            .map(\.definition)
        return BuiltInSections(
            visibleBuiltIns: visibleBuiltIns,
            hiddenBuiltIns: hiddenBuiltIns
        )
    }

    struct BuiltInSections: Equatable {
        let visibleBuiltIns: [AgentWorkflowDefinition]
        let hiddenBuiltIns: [AgentWorkflowDefinition]
    }
}

// MARK: - Agent Workflow Definition

/// Unified wrapper representing either a built-in or custom workflow.
/// Backward-compatible with legacy persisted sessions that stored `AgentWorkflow` raw strings.
///
/// Related:
/// - Built-in catalog: `AgentWorkflow` enum (above)
/// - Storage: `AgentWorkflowStore` loads custom workflows from `~/Library/Application Support/RepoPrompt CE/Workflows/`
/// - UI: `AgentWorkflowsPopoverView` displays both built-in and custom workflows
public struct AgentWorkflowDefinition: Sendable, Identifiable, Equatable, Hashable {
    // MARK: Source

    public enum Source: Sendable, Equatable, Hashable {
        case builtIn(AgentWorkflow)
        case custom(id: UUID)
    }

    public let source: Source

    // MARK: Display metadata

    public var displayName: String
    public var iconName: String
    public var accentColorHex: String?
    public var tooltipText: String?
    public var descriptionText: String?

    /// Runtime-only template body (not persisted). Present when selected from the picker.
    public var template: String?

    // MARK: Identifiable

    public var id: String {
        switch source {
        case let .builtIn(workflow): workflow.canonicalID
        case let .custom(uuid): "custom-\(uuid.uuidString)"
        }
    }

    // MARK: Convenience

    public var isBuiltIn: Bool {
        if case .builtIn = source { return true }
        return false
    }

    public var isCustom: Bool {
        if case .custom = source { return true }
        return false
    }

    public var builtInWorkflow: AgentWorkflow? {
        if case let .builtIn(w) = source { return w }
        return nil
    }

    public var customID: UUID? {
        if case let .custom(id) = source { return id }
        return nil
    }

    /// Accent color resolved from hex string or built-in enum color.
    public var accentColor: Color {
        if let builtIn = builtInWorkflow {
            return builtIn.accentColor
        }
        if let hex = accentColorHex {
            return Color(hex: hex) ?? .secondary
        }
        return .secondary
    }

    // MARK: Init

    /// Create from a built-in workflow (delegates display metadata to the enum).
    public init(builtIn workflow: AgentWorkflow) {
        source = .builtIn(workflow)
        displayName = workflow.displayName
        iconName = workflow.iconName
        tooltipText = workflow.tooltipText
        descriptionText = workflow.descriptionText
        accentColorHex = workflow.accentColorHex
        template = workflow.template
    }

    /// Create from a custom workflow loaded from disk.
    public init(
        customID: UUID,
        displayName: String,
        iconName: String = "gearshape.fill",
        accentColorHex: String? = nil,
        tooltipText: String? = nil,
        descriptionText: String? = nil,
        template: String? = nil
    ) {
        source = .custom(id: customID)
        self.displayName = displayName
        self.iconName = iconName
        self.accentColorHex = accentColorHex
        self.tooltipText = tooltipText
        self.descriptionText = descriptionText
        self.template = template
    }

    // MARK: Template wrapping (shared logic)

    /// Strips YAML frontmatter (`--- ... ---`) from a template string.
    public static func stripYAMLFrontmatter(_ text: String) -> String {
        var body = text
        if body.hasPrefix("---") {
            let searchRange = body.index(body.startIndex, offsetBy: 3) ..< body.endIndex
            if let closingRange = body.range(of: "\n---", range: searchRange) {
                body = String(body[closingRange.upperBound...])
                    .trimmingCharacters(in: .newlines)
            }
        }
        return body
    }

    /// Wraps user text by stripping YAML frontmatter and replacing `$ARGUMENTS`.
    public static func wrap(template: String, userText: String) -> String {
        var body = stripYAMLFrontmatter(template)
        body = body.replacingOccurrences(of: "$ARGUMENTS", with: userText)
        return body
    }

    /// Wraps user text using this definition's template. Falls back to raw text if no template.
    public func wrapUserText(
        _ text: String,
        includeBuiltInSessionCleanupGuidance: Bool = true
    ) -> String {
        wrapUserText(text, housekeeping: .init(enabled: includeBuiltInSessionCleanupGuidance))
    }

    func wrapUserText(_ text: String, housekeeping: RepoPromptWorkflowPrompts.Housekeeping) -> String {
        if let builtInWorkflow {
            return builtInWorkflow.wrapUserText(text, housekeeping: housekeeping)
        }
        guard let template else { return text }
        return Self.wrap(template: template, userText: text)
    }
}

// MARK: - AgentWorkflowDefinition + Codable

extension AgentWorkflowDefinition: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, customID, displayName, iconName, accentColorHex, tooltipText, descriptionText
    }

    /// Decodes from either a legacy raw-value string (built-in) or a keyed object (custom).
    public init(from decoder: Decoder) throws {
        // Try legacy single-string format first (backward compat with existing sessions)
        if let singleValue = try? decoder.singleValueContainer(),
           let rawValue = try? singleValue.decode(String.self),
           let builtIn = AgentWorkflow(rawValue: rawValue)
        {
            self.init(builtIn: builtIn)
            return
        }

        // Decode keyed object (custom workflow)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)

        if kind == "builtIn",
           let name = try container.decodeIfPresent(String.self, forKey: .displayName),
           let builtIn = AgentWorkflow.allCases.first(where: { $0.displayName == name }) ?? AgentWorkflow.allCases.first
        {
            self.init(builtIn: builtIn)
            return
        }

        let customID = try container.decode(UUID.self, forKey: .customID)
        let displayName = try container.decode(String.self, forKey: .displayName)
        let iconName = try container.decodeIfPresent(String.self, forKey: .iconName) ?? "gearshape.fill"
        let accentColorHex = try container.decodeIfPresent(String.self, forKey: .accentColorHex)
        let tooltipText = try container.decodeIfPresent(String.self, forKey: .tooltipText)
        let descriptionText = try container.decodeIfPresent(String.self, forKey: .descriptionText)

        self.init(
            customID: customID,
            displayName: displayName,
            iconName: iconName,
            accentColorHex: accentColorHex,
            tooltipText: tooltipText,
            descriptionText: descriptionText,
            template: nil // Template not persisted
        )
    }

    /// Encodes built-in workflows as single raw-value strings (preserves legacy format).
    /// Custom workflows encode as keyed objects with metadata snapshot.
    public func encode(to encoder: Encoder) throws {
        if case let .builtIn(workflow) = source {
            var container = encoder.singleValueContainer()
            try container.encode(workflow.rawValue)
            return
        }

        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("custom", forKey: .kind)
        try container.encode(customID, forKey: .customID)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(iconName, forKey: .iconName)
        try container.encodeIfPresent(accentColorHex, forKey: .accentColorHex)
        try container.encodeIfPresent(tooltipText, forKey: .tooltipText)
        try container.encodeIfPresent(descriptionText, forKey: .descriptionText)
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
        let disabled = ToolAvailabilityStore.shared.effectiveDisabledTools
        return .init(
            enabled: enabled && ServerNetworkManager.shared.toolsGloballyEnabled,
            sessionCleanupAvailable: !disabled.contains("agent_manage") && supports(.agentManage(["cleanup_sessions", "list_sessions"])),
            fileDeletionAvailable: !disabled.contains("file_actions") && supports(.fileActions(["delete"]))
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
        evaluate(
            workflow?.builtInWorkflow,
            routeToolSupport: routeToolSupport, sessionPolicy: sessionPolicy,
            disabledToolNames: ToolAvailabilityStore.shared.effectiveDisabledTools,
            isMCPEnabled: ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }
}
