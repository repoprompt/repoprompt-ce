import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

package struct AgentSessionIndexEntry: Identifiable, Equatable {
    package let id: UUID
    package let tabID: UUID
    package var name: String
    package var lastUserMessageAt: Date?
    package var savedAt: Date
    package var lastRunStateRaw: String?
    package var itemCount: Int
    package var agentKindRaw: String?
    package var agentModelRaw: String?
    package var agentReasoningEffortRaw: String?
    package var acpModelParameterSelections: [ACPModelParameterSelection] = []
    package var autoEditEnabled: Bool
    package var autoWakeOnOversightUpdates: Bool = false
    package var agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = []
    package var routineWakeIntervalEnabled: Bool = false
    package var routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds
    package var periodicIdleWakeEnabled: Bool = false
    package var periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds
    package var parentSessionID: UUID?
    package var createdByOverseerSessionID: UUID?
    /// Mutable organizational placement; `nil` follows spawn provenance.
    package var organizationalParentID: UUID?
    package var delegationScopeID: UUID?
    package var hasUnknownConversationContent: Bool
    package var isMCPOriginated: Bool
    package var worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary]
    package var activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary]
    package var originWorkflowID: String?
    package var originWorkflowDisplayName: String?
    package var lastRunStartedAt: Date?

    package init(
        id: UUID,
        tabID: UUID,
        name: String,
        lastUserMessageAt: Date? = nil,
        savedAt: Date,
        lastRunStateRaw: String? = nil,
        itemCount: Int,
        agentKindRaw: String? = nil,
        agentModelRaw: String? = nil,
        agentReasoningEffortRaw: String? = nil,
        acpModelParameterSelections: [ACPModelParameterSelection] = [],
        autoEditEnabled: Bool,
        autoWakeOnOversightUpdates: Bool = false,
        agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = [],
        routineWakeIntervalEnabled: Bool = false,
        routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
        parentSessionID: UUID? = nil,
        createdByOverseerSessionID: UUID? = nil,
        organizationalParentID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        hasUnknownConversationContent: Bool,
        isMCPOriginated: Bool,
        worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary],
        activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary],
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil
    ) {
        self.id = id
        self.tabID = tabID
        self.name = name
        self.lastUserMessageAt = lastUserMessageAt
        self.savedAt = savedAt
        self.lastRunStateRaw = lastRunStateRaw
        self.itemCount = itemCount
        self.agentKindRaw = agentKindRaw
        self.agentModelRaw = agentModelRaw
        self.agentReasoningEffortRaw = agentReasoningEffortRaw
        self.acpModelParameterSelections = acpModelParameterSelections
        self.autoEditEnabled = autoEditEnabled
        self.autoWakeOnOversightUpdates = autoWakeOnOversightUpdates
        self.agentSessionLinkAutoWakeTargetSessionIDs = agentSessionLinkAutoWakeTargetSessionIDs
        self.routineWakeIntervalEnabled = routineWakeIntervalEnabled
        self.routineWakeIntervalSeconds = routineWakeIntervalSeconds
        self.periodicIdleWakeEnabled = periodicIdleWakeEnabled
        self.periodicIdleWakeIntervalSeconds = periodicIdleWakeIntervalSeconds
        self.parentSessionID = parentSessionID
        self.createdByOverseerSessionID = createdByOverseerSessionID
        self.organizationalParentID = organizationalParentID
        self.delegationScopeID = delegationScopeID
        self.hasUnknownConversationContent = hasUnknownConversationContent
        self.isMCPOriginated = isMCPOriginated
        self.worktreeBindingSummaries = worktreeBindingSummaries
        self.activeWorktreeMergeSummaries = activeWorktreeMergeSummaries
        self.originWorkflowID = originWorkflowID
        self.originWorkflowDisplayName = originWorkflowDisplayName
        self.lastRunStartedAt = lastRunStartedAt
    }
}
