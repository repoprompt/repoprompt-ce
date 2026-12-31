import Foundation
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct AgentDraftRestorationProps: Equatable {
    let id: UUID
    let tabID: UUID
    let text: String
    let message: String
    let strategy: AgentModeRunService.DraftRestorationStrategy
    let operation: AgentComposerDraftRestorationOperation?

    init(_ event: AgentModeViewModel.DraftRestorationEvent) {
        id = event.id
        tabID = event.tabID
        text = event.text
        message = event.message
        strategy = event.strategy
        operation = event.operation
    }
}

struct AgentStagedSlashCommandProps: Equatable {
    enum Kind: Equatable {
        case codexGoal
    }

    enum GoalAction: String, Equatable {
        case setObjective
        case show
        case pause
        case resume
        case clear
    }

    let kind: Kind
    let displayText: String
    let action: GoalAction
    let selectedWorkflowName: String?
    let appliesSelectedWorkflowContext: Bool
}

struct OracleBackgroundCancelTarget: Equatable {
    let owner: OracleBackgroundInvocationRegistry.Owner
    let epoch: UUID
    weak var session: AgentTabSession?
    var parentTerminalCommitID: UUID?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.epoch == rhs.epoch && lhs.session === rhs.session
            && lhs.parentTerminalCommitID == rhs.parentTerminalCommitID
    }
}

/// A locally admitted message waiting for routing/session preparation, not yet provider-dispatched.
/// Kept out of chatItems so it cannot change fresh-task routing eligibility or be persisted as sent.
struct AgentComposerPendingSubmission: Equatable, Identifiable {
    let id: UUID
    let sourceTabID: UUID
    var destinationTabID: UUID
    let text: String
    let repromptDraft: AgentRepromptUIStore.SubmittedDraft
    let originalDraft: String?
    var isChoosingWorkflow = false
}

struct AgentComposerSubmissionLatch {
    struct CompletionEffects: Equatable {
        let matchedAttempt: Bool
        let shouldClearInput: Bool
        let blockedMessage: String?

        static let stale = CompletionEffects(
            matchedAttempt: false,
            shouldClearInput: false,
            blockedMessage: nil
        )
    }

    private(set) var activeAttemptsByTabID: [UUID: AgentComposerSubmitAttempt] = [:]
    private(set) var inputRevision: UInt64 = 0
    struct Notice: Equatable {
        let tabID: UUID?
        let revision: UInt64
        let message: String
        let duration: Duration
    }

    private(set) var noticeRevision: UInt64 = 0
    private var notice: Notice?

    func isLatched(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return activeAttemptsByTabID[tabID] != nil
    }

    func activeAttemptID(for tabID: UUID?) -> UUID? {
        guard let tabID else { return nil }
        return activeAttemptsByTabID[tabID]?.id
    }

    mutating func advanceInputRevision() {
        inputRevision &+= 1
    }

    func notice(for tabID: UUID?) -> Notice? {
        notice?.tabID == tabID ? notice : nil
    }

    mutating func presentNotice(_ message: String, for tabID: UUID?, blockedSend: Bool = false) {
        guard !message.isEmpty else { return }
        noticeRevision &+= 1
        notice = Notice(tabID: tabID, revision: noticeRevision, message: message, duration: blockedSend ? .seconds(8) : .seconds(3))
    }

    mutating func presentRestorationNotice(_ event: AgentDraftRestorationProps, for tabID: UUID?) {
        guard event.tabID == tabID else { return }
        // Give composed restorations time to explain why text returned. Simple
        // confirmations such as undoing a re-prompt keep their shorter duration.
        presentNotice(event.message, for: tabID, blockedSend: event.operation != nil)
    }

    mutating func dismissNotice(revision: UInt64) {
        guard notice?.revision == revision else { return }
        notice = nil
    }

    /// A late completion can still hold the previous view's tab ID.
    mutating func retireNotices() {
        noticeRevision &+= 1
        notice = nil
    }

    mutating func begin(
        target: AgentComposerSubmitTarget,
        rawDraftSnapshot: String,
        attemptID: UUID = UUID(),
        requiresActiveSteering: Bool = false
    ) -> AgentComposerSubmitAttempt? {
        guard activeAttemptsByTabID[target.tabID] == nil else { return nil }
        let attempt = AgentComposerSubmitAttempt(
            id: attemptID,
            target: target,
            inputRevision: inputRevision,
            noticeRevision: noticeRevision,
            rawDraftSnapshot: rawDraftSnapshot,
            requiresActiveSteering: requiresActiveSteering
        )
        activeAttemptsByTabID[target.tabID] = attempt
        return attempt
    }

    @discardableResult
    mutating func cancel(_ attempt: AgentComposerSubmitAttempt) -> Bool {
        guard activeAttemptsByTabID[attempt.sourceTabID]?.id == attempt.id else { return false }
        activeAttemptsByTabID.removeValue(forKey: attempt.sourceTabID)
        return true
    }

    mutating func complete(
        _ attempt: AgentComposerSubmitAttempt,
        result: AgentModeViewModel.UserTurnSubmissionResult,
        currentTabID: UUID?,
        currentRawDraft: String
    ) -> CompletionEffects {
        guard activeAttemptsByTabID[attempt.sourceTabID]?.id == attempt.id else {
            return .stale
        }
        activeAttemptsByTabID.removeValue(forKey: attempt.sourceTabID)

        let inputStillMatches = currentTabID == attempt.sourceTabID
            && inputRevision == attempt.inputRevision
            && currentRawDraft == attempt.rawDraftSnapshot
        switch result {
        case .submitted:
            return CompletionEffects(
                matchedAttempt: true,
                shouldClearInput: inputStillMatches,
                blockedMessage: nil
            )
        case let .blocked(message):
            let mayPublishNotice = inputStillMatches && noticeRevision == attempt.noticeRevision
            return CompletionEffects(
                matchedAttempt: true,
                shouldClearInput: false,
                blockedMessage: mayPublishNotice ? message : nil
            )
        }
    }
}

struct AgentComposerModelParameterControlProps: Equatable, Identifiable {
    let providerID: ACPProviderID
    let kind: ACPModelParameterKind
    let baseModelRaw: String
    let configID: String
    let displayName: String
    let selectedValueRaw: String
    var savedValueRaw: String?
    let selectedDisplayName: String
    let choices: [ACPModelParameterChoice]
    /// OpenCode only: the demand-scoped discovery key this control's metadata came from. The
    /// setter rejects a click whose key is missing or no longer matches the current target, so a
    /// stale menu can never retarget a selection to a different workspace/model. Cursor leaves
    /// this nil (its catalogue is static and needs no demand-scoped authority).
    let openCodeDiscoveryKey: OpenCodeACPModelParameterKey?

    var id: String {
        "\(kind.rawValue):\(configID)"
    }

    var accessibilityLabel: String {
        displayName
    }

    var isSavedValueUnavailable: Bool {
        (providerID == .openCode || providerID == .cursor) && !choices.contains { $0.rawValue == selectedValueRaw }
    }

    var tooltip: String {
        isSavedValueUnavailable
            ? "Saved \(displayName) value ‘\(selectedValueRaw)’ is not currently advertised. Choose a supported value before running."
            : displayName
    }

    var accessibilityValue: String {
        isSavedValueUnavailable ? "\(selectedDisplayName), unavailable" : selectedDisplayName
    }
}

struct AgentComputerUseComposerProps: Equatable {
    let isVisible: Bool
    let isOn: Bool
    let isBusy: Bool
    static let hidden = Self(isVisible: false, isOn: false, isBusy: false)
}

extension AgentTabSession {
    var imageAttachmentNotice: AgentImageAttachmentNoticeProps? {
        attachmentNotice.map { .init(id: $0.id, tabID: tabID, message: $0.message) }
    }
}

/// A one-shot composer notice explaining why files could not be attached.
struct AgentImageAttachmentNoticeProps: Equatable {
    let id: UUID
    let tabID: UUID
    let message: String
}

/// Compact display model for one user-queued composer message shown above the editor.
struct AgentQueuedComposerMessageProps: Equatable, Identifiable {
    let id: UUID
    let displayText: String
    let attachmentCount: Int
    let taggedFileCount: Int
    let workflowName: String?
    let isReserved: Bool
    let canPromoteNow: Bool
}

struct AgentComposerProps: Equatable {
    enum ManualEffortControl: Equatable {
        case codex
        case claude
    }

    /// Auto Effort status is informational; users can still choose the fallback effort.
    var manualEffortControl: ManualEffortControl? {
        guard hasAvailableAgentProviders, !isGlobalModelRouterControllingFreshTask else { return nil }
        if selectedAgent == .codexExec { return .codex }
        if selectedAgent.usesClaudeTooling, providerControls?.claudeTools != nil,
           !AgentModelCatalog.supportedClaudeEfforts(forSelectedModelRaw: selectedModelRaw, agentKind: selectedAgent).isEmpty
        {
            return .claude
        }
        return nil
    }

    var computerUse: AgentComputerUseComposerProps = .hidden
    var imageAttachmentNotice: AgentImageAttachmentNoticeProps?
    var submitDisabledReason: String?
    let currentTabID: UUID?
    let submitTarget: AgentComposerSubmitTarget?
    let attachments: AgentAttachmentStripSnapshot
    let runState: AgentSessionRunState
    let cancelTarget: AgentRunCancelTarget?
    let backgroundCancelTarget: OracleBackgroundCancelTarget?
    let isAgentBusy: Bool
    let isWaitingForInstruction: Bool
    let canUseLinkedAgentSession: Bool
    let isCurrentTabMCPControlled: Bool
    let areModelControlsDisabled: Bool
    let providerControls: AgentProviderControlsBinding?
    let isCodexRunActive: Bool
    let hasAvailableAgentProviders: Bool
    let canSendWithCurrentProvider: Bool
    let isRoutingFreshTask: Bool
    let isGlobalModelRouterControllingFreshTask: Bool
    let automaticRouterServiceName: String?
    let autoEffortServiceName: String?
    let unavailableSelectedAgentMessage: String?
    let selectedAgent: AgentProviderKind
    var selectedModelRaw: String
    var selectedModelDisplayName: String
    var selectedReasoningEffortRaw: String?
    var selectedReasoningEffortDisplayName: String
    var acpModelParameterControls: [AgentComposerModelParameterControlProps]
    let availableAgents: [AgentProviderKind]
    let isProviderPickerLockedForCurrentTab: Bool
    let lockedAgentSelectionMessage: String?
    let autoEditEnabled: Bool
    let stagedSlashCommand: AgentStagedSlashCommandProps?
    let draftRestorationEvent: AgentDraftRestorationProps?
    let fileTagLookupContextIdentity: AgentWorkspaceLookupContextIdentity
    var draftText: String?
    var draftReplacementSequence: UInt64 = 0
    var canQueueWhileRunning: Bool = false
    var canSteerWhileRunning: Bool = false
    var hasSelectedWorkflow: Bool = false
    var queuedMessages: [AgentQueuedComposerMessageProps] = []

    enum FollowUpKey {
        case returnKey, alternate, tab
    }

    /// A nil result leaves the keystroke with the ordinary editor or Send path.
    func followUpAction(for key: FollowUpKey, behavior: AgentFollowUpBehavior, shortcutsEnabled: Bool) -> AgentFollowUpBehavior? {
        guard stagedSlashCommand == nil else { return nil }
        switch key {
        case .returnKey:
            // Let the live session explain a queue refusal instead of sending immediately.
            return canQueueWhileRunning || runState.isActive || submitTarget?.expectedRunState.isActive == true ? behavior : nil
        case .tab: return shortcutsEnabled && canQueueWhileRunning ? .queue : nil
        case .alternate:
            guard shortcutsEnabled, canQueueWhileRunning else { return nil }
            return behavior == .queue ? .steer : .queue
        }
    }

    func backgroundStopTarget(inputText: String) -> OracleBackgroundCancelTarget? {
        guard cancelTarget == nil, !isRoutingFreshTask,
              inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !attachments.hasAttachments, !attachments.hasTaggedFiles, stagedSlashCommand == nil
        else { return nil }
        return backgroundCancelTarget
    }

    static let empty = AgentComposerProps(
        currentTabID: nil,
        submitTarget: nil,
        attachments: AgentAttachmentStripSnapshot(
            attachments: [],
            taggedFileAttachments: []
        ),
        runState: .idle,
        cancelTarget: nil,
        backgroundCancelTarget: nil,
        isAgentBusy: false,
        isWaitingForInstruction: false,
        canUseLinkedAgentSession: false,
        isCurrentTabMCPControlled: false,
        areModelControlsDisabled: false,
        providerControls: nil,
        isCodexRunActive: false,
        hasAvailableAgentProviders: false,
        canSendWithCurrentProvider: false,
        isRoutingFreshTask: false,
        isGlobalModelRouterControllingFreshTask: false,
        automaticRouterServiceName: nil,
        autoEffortServiceName: nil,
        unavailableSelectedAgentMessage: nil,
        selectedAgent: .claudeCode,
        selectedModelRaw: AgentModel.defaultModel.rawValue,
        selectedModelDisplayName: AgentModel.defaultModel.displayName,
        selectedReasoningEffortRaw: nil,
        selectedReasoningEffortDisplayName: "",
        acpModelParameterControls: [],
        availableAgents: [],
        isProviderPickerLockedForCurrentTab: false,
        lockedAgentSelectionMessage: nil,
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        stagedSlashCommand: nil,
        draftRestorationEvent: nil,
        fileTagLookupContextIdentity: AgentWorkspaceLookupContextSource(
            activeAgentSessionID: nil,
            worktreeBindings: []
        ).identity
    )
}
