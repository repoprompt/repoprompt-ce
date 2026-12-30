import Foundation
import Observation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptProviderQuota

struct AgentExecutionLocationProps: Equatable {
    let tabID: UUID
    let selection: AgentModeViewModel.InitialStartLocation
    let indicator: AgentWorktreeIndicator?
    let isInitialSelection: Bool
    let isEnabled: Bool
    let isOperationInProgress: Bool
    let requiresActiveRunConfirmation: Bool
    let disabledReason: String?
}

struct AgentModelRouterPillProps: Equatable {
    let isOn: Bool
    let isAvailable: Bool
    let isRouting: Bool
    let disabledReason: String?
    let routedModelDisplayName: String?
    var usageBalancing = false
}

struct AgentUsageBalancingPillProps: Equatable {
    var isOn = false
    var strategyTitle = ""
    var movedModelDisplayName: String?
    var lastReasonSummary: String?
    var poolStatusSummary: String?
}

struct AgentAutoEffortPillProps: Equatable {
    let isOn: Bool
    let isAvailable: Bool
    let isJudging: Bool
    let feedback: AutoEffortTurnFeedback?
}

struct AgentRepromptPillProps: Equatable {
    var enabledIntent = false
    var isOn = false
    var isAvailable = false
    var isPreparing = false
    var modelDisplayName: String?
    var unavailableReason: String?
    var dataDisclosure: [String] = []
    var configuredModels: [AIModel] = []
    var resolvedModel: AIModel?
    var modelSelectionRaw = ""
}

struct AgentKeepAlivePillProps: Equatable {
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    let enabled: Bool
    let requiresOversight: Bool
    let intervalSeconds: Int
}

struct AgentUsagePillInput: Equatable {
    let target: ProviderQuotaSettingsTarget
    let antigravityGroup: AntigravityUsageGroup?

    static func resolve(
        hasLoadedSession: Bool,
        hasAvailableAgentProviders: Bool,
        isGlobalModelRouterControllingFreshTask: Bool,
        selectedAgent: AgentProviderKind,
        isSelectedAgentAvailable: Bool,
        selectedModelRaw: String
    ) -> Self? {
        guard hasLoadedSession,
              hasAvailableAgentProviders,
              !isGlobalModelRouterControllingFreshTask,
              isSelectedAgentAvailable,
              !selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let target = ProviderQuotaSettingsTarget(agent: selectedAgent)
        else { return nil }
        let group: AntigravityUsageGroup? = target == .antigravity
            ? AntigravityModelSpecifier(raw: selectedModelRaw).quotaGroup.flatMap(AntigravityUsageGroup.init(rawValue:))
            : nil
        return Self(target: target, antigravityGroup: group)
    }
}

struct AgentCodexWindowProps: Equatable {
    let sessionIdentity: ObjectIdentifier
    let binding: AgentPersistentSessionBindingIdentity?
    private let selectionRaw: String?
    private let threadID: String?
    let isBusy: Bool

    var selection: CodexContextWindowPreferences.Selection? {
        selectionRaw.flatMap(CodexContextWindowPreferences.Selection.init(rawValue:))
    }

    @MainActor
    init?(_ session: AgentTabSession) {
        guard session.selectedAgent == .codexExec, session.hasLoadedPersistedState,
              session.operationAdmissionFailureMessage == nil else { return nil }
        sessionIdentity = ObjectIdentifier(session)
        binding = session.persistentSessionBindingIdentity
        selectionRaw = session.codexContextWindowSelectionRaw
        threadID = session.codexConversationID
        isBusy = session.runState.isActive
    }
}

struct AgentStatusPillsSnapshot: Equatable {
    let currentTabID: UUID?
    let selectedWorkflow: AgentWorkflowDefinition?
    let stagedSlashCommand: AgentStagedSlashCommandProps?
    let selectedAgent: AgentProviderKind
    let autoEditPermissionGuidance: AgentModeViewModel.AutoEditPermissionGuidance?
    let runState: AgentSessionRunState
    let autoEditEnabled: Bool
    let interviewFirst: Bool
    let modelRouter: AgentModelRouterPillProps
    let autoEffort: AgentAutoEffortPillProps
    let executionLocation: AgentExecutionLocationProps?
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?
    /// Cross-window oversight projection for the tab currently on screen.
    ///
    /// It lives in this snapshot so the pill row never has to observe the full view model; the link
    /// bridge owns the values and republishes them from authority change events.
    let monitor: AgentMonitorPillProps
    var codexWindow: AgentCodexWindowProps?
    var keepAlive: AgentKeepAlivePillProps?
    var reprompt = AgentRepromptPillProps()
    var usageBalancing = AgentUsageBalancingPillProps()
    var usagePill: AgentUsagePillInput?

    static let empty = AgentStatusPillsSnapshot(
        currentTabID: nil,
        selectedWorkflow: nil,
        stagedSlashCommand: nil,
        selectedAgent: .claudeCode,
        autoEditPermissionGuidance: nil,
        runState: .idle,
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        interviewFirst: false,
        modelRouter: AgentModelRouterPillProps(
            isOn: false,
            isAvailable: false,
            isRouting: false,
            disabledReason: "Configure Model Router in Settings.",
            routedModelDisplayName: nil
        ),
        autoEffort: AgentAutoEffortPillProps(
            isOn: false,
            isAvailable: false,
            isJudging: false,
            feedback: nil
        ),
        executionLocation: nil,
        activeAgentSessionID: nil,
        activeRunID: nil,
        monitor: .empty
    )
}

/// Status pills can still describe the old tab while the new one is being presented.
struct AgentContextDrawerSession: Equatable {
    let tabID: UUID?
    let sessionID: UUID?

    func sessionID(for presentedTabID: UUID?) -> UUID? {
        guard let presentedTabID, tabID == presentedTabID else { return nil }
        return sessionID
    }
}

extension AgentStatusPillsSnapshot {
    var drawerSession: AgentContextDrawerSession {
        AgentContextDrawerSession(tabID: currentTabID, sessionID: activeAgentSessionID)
    }
}

@MainActor
@Observable
final class AgentStatusPillsUIStore {
    @ObservationIgnored var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    private(set) var snapshot: AgentStatusPillsSnapshot
    /// Narrow drawer-session slice updated only when the tab/session pair changes,
    /// so the presented context drawer never invalidates on unrelated pill updates.
    private(set) var drawerSession: AgentContextDrawerSession
    @ObservationIgnored private(set) var revision: UInt64 = 0

    init(snapshot: AgentStatusPillsSnapshot = .empty) {
        self.snapshot = snapshot
        drawerSession = snapshot.drawerSession
    }

    func update(_ nextSnapshot: AgentStatusPillsSnapshot) {
        guard snapshot != nextSnapshot else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("statusPills", published: false)
            #endif
            return
        }
        snapshot = nextSnapshot
        if drawerSession != nextSnapshot.drawerSession {
            drawerSession = nextSnapshot.drawerSession
        }
        revision &+= 1
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                "statusPills",
                published: true,
                details: [
                    "revision": String(revision),
                    "runState": String(describing: snapshot.runState),
                    "tabID": perfRecorder.shortID(snapshot.currentTabID)
                ]
            )
        #endif
    }
}
