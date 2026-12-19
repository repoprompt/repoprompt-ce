import Foundation
import RepoPromptDomainRuntime

/// Status/activity-only projection for one exact live candidate.
///
/// Deliberately separate from `DomainAgentSessionObservationSnapshot`: that value carries the
/// agent-facing assistant preview, which costs a transcript scan plus oversight-scoped redaction.
/// Rendering a status pill reads only run-state, pending-interaction, and canonical activity fields.
// swiftformat:disable:next redundantSendable
package struct AgentSessionLinkStatusProjection: Equatable, Sendable {
    package let status: DomainAgentSessionLinkStatus
    package let pendingInteractionKind: DomainAgentSessionLinkPendingInteractionKind?
    package let lastActivityAt: Date?

    package init(
        status: DomainAgentSessionLinkStatus,
        pendingInteractionKind: DomainAgentSessionLinkPendingInteractionKind?,
        lastActivityAt: Date? = nil
    ) {
        self.status = status
        self.pendingInteractionKind = pendingInteractionKind
        self.lastActivityAt = lastActivityAt
    }
}

/// Conservative send-readiness blockers for the published snapshot.
///
/// The authoritative admission decision belongs to the send transaction; these blockers tell an
/// observer whether attempting a send is currently plausible. Every non-lifecycle blocker checked
/// by `AgentSessionLinkDeliveryReadiness` must appear here so `idle_for_send` and `until: "sendable"`
/// agree with admission.
// swiftformat:disable:next redundantSendable
package enum AgentSessionLinkSendBlocker: String, Sendable {
    case sessionUnavailable = "session_unavailable"
    case statusNotIdle = "status_not_idle"
    case runStateActive = "run_state_active"
    case persistedStateNotLoaded = "persisted_state_not_loaded"
    case bindingTransitionInProgress = "binding_transition_in_progress"
    case terminalCommitInProgress = "terminal_commit_in_progress"
    case mcpFollowUpRunPending = "mcp_follow_up_run_pending"
    case composerSubmissionInFlight = "composer_submission_in_flight"
    case preparingInitialWorktree = "preparing_initial_worktree"
    case changingExecutionLocation = "changing_execution_location"
    case directFollowUp = "pending_direct_send"
    case pendingInstructions = "pending_instructions"
    case pendingACPSteeringInstructions = "pending_acp_steering_instructions"
    case pendingClaudeSteeringInstructions = "pending_claude_steering_instructions"
    case pendingAutoWake = "pending_auto_wake"
    case pendingSelfCompact = "pending_self_compact"
    case stopInProgress = "stop_in_progress"
    case backgroundCompactionSettling = "background_compaction_settling"
    case candidateClosing = "candidate_closing"
    case targetSubscriptionReadOnly = "target_subscription_read_only"
    case providerSwitchUnconfirmed = "provider_switch_unconfirmed"
    case providerHandoverNeedsReview = "provider_handover_needs_review"
}

/// One sample of every send-readiness condition evaluated by `AgentSessionLinkObservationProjection`.
// swiftformat:disable:next redundantSendable
package struct AgentSessionLinkSendReadinessInputs: Sendable {
    package var status: DomainAgentSessionLinkStatus
    package var runStateIsActive: Bool
    package var hasLoadedPersistedState: Bool
    package var bindingTransitionInProgress: Bool
    package var terminalCommitInProgress: Bool
    package var mcpFollowUpRunPending: Bool
    package var isComposerSubmissionInFlight: Bool
    package var isPreparingInitialWorktree: Bool
    package var isChangingExecutionLocation: Bool
    package var hasDirectFollowUps: Bool
    package var hasPendingInstructions: Bool
    package var hasPendingACPSteeringInstructions: Bool
    package var hasPendingClaudeSteeringInstructions: Bool
    package var hasPendingAutoWake: Bool
    package var hasPendingSelfCompact: Bool
    package var stopInProgress: Bool
    package var backgroundCompactionSettling: Bool
    package var isCandidateClosing: Bool
    package var subscriptionAccountReadOnly: Bool
    package var providerSwitchUnconfirmed: Bool
    package var providerHandoverNeedsReview: Bool

    package init(
        status: DomainAgentSessionLinkStatus,
        runStateIsActive: Bool,
        hasLoadedPersistedState: Bool,
        bindingTransitionInProgress: Bool,
        terminalCommitInProgress: Bool,
        mcpFollowUpRunPending: Bool,
        isComposerSubmissionInFlight: Bool,
        isPreparingInitialWorktree: Bool,
        isChangingExecutionLocation: Bool,
        hasDirectFollowUps: Bool = false,
        hasPendingInstructions: Bool,
        hasPendingACPSteeringInstructions: Bool,
        hasPendingClaudeSteeringInstructions: Bool,
        hasPendingAutoWake: Bool,
        hasPendingSelfCompact: Bool,
        stopInProgress: Bool,
        backgroundCompactionSettling: Bool = false,
        isCandidateClosing: Bool,
        subscriptionAccountReadOnly: Bool = false,
        providerSwitchUnconfirmed: Bool = false,
        providerHandoverNeedsReview: Bool = false
    ) {
        self.status = status
        self.runStateIsActive = runStateIsActive
        self.hasLoadedPersistedState = hasLoadedPersistedState
        self.bindingTransitionInProgress = bindingTransitionInProgress
        self.terminalCommitInProgress = terminalCommitInProgress
        self.mcpFollowUpRunPending = mcpFollowUpRunPending
        self.isComposerSubmissionInFlight = isComposerSubmissionInFlight
        self.isPreparingInitialWorktree = isPreparingInitialWorktree
        self.isChangingExecutionLocation = isChangingExecutionLocation
        self.hasDirectFollowUps = hasDirectFollowUps
        self.hasPendingInstructions = hasPendingInstructions
        self.hasPendingACPSteeringInstructions = hasPendingACPSteeringInstructions
        self.hasPendingClaudeSteeringInstructions = hasPendingClaudeSteeringInstructions
        self.hasPendingAutoWake = hasPendingAutoWake
        self.hasPendingSelfCompact = hasPendingSelfCompact
        self.stopInProgress = stopInProgress
        self.backgroundCompactionSettling = backgroundCompactionSettling
        self.isCandidateClosing = isCandidateClosing
        self.subscriptionAccountReadOnly = subscriptionAccountReadOnly
        self.providerSwitchUnconfirmed = providerSwitchUnconfirmed
        self.providerHandoverNeedsReview = providerHandoverNeedsReview
    }
}

/// Pure, view-model-independent session observation and send-readiness projections.
package enum AgentSessionLinkObservationProjection {
    package static func unavailableSnapshot(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> DomainAgentSessionObservationSnapshot {
        DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID,
            displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName,
            status: .idle,
            board: DomainAgentSessionLaneBoard(
                runOutcome: .none,
                failureReason: nil,
                sendBlockers: [AgentSessionLinkSendBlocker.sessionUnavailable.rawValue],
                subagentRunning: 0,
                subagentFinished: 0
            ),
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 0,
            lastActivityAt: Date()
        )
    }

    package static func laneFailureReason(
        for runState: AgentSessionRunState,
        stamped: DomainAgentRunSnapshot.FailureReason?
    ) -> DomainAgentSessionLaneBoard.FailureReason? {
        switch runState {
        case .cancelled:
            .cancelled
        case .failed:
            stamped.flatMap { DomainAgentSessionLaneBoard.FailureReason(rawValue: $0.rawValue) }
        case .idle, .running, .waitingForUser, .waitingForQuestion, .waitingForApproval, .completed:
            nil
        }
    }

    package static func sendBlockers(_ input: AgentSessionLinkSendReadinessInputs) -> [AgentSessionLinkSendBlocker] {
        var blockers: [AgentSessionLinkSendBlocker] = []
        if input.status != .idle { blockers.append(.statusNotIdle) }
        if input.runStateIsActive { blockers.append(.runStateActive) }
        if !input.hasLoadedPersistedState { blockers.append(.persistedStateNotLoaded) }
        if input.bindingTransitionInProgress { blockers.append(.bindingTransitionInProgress) }
        if input.terminalCommitInProgress { blockers.append(.terminalCommitInProgress) }
        if input.mcpFollowUpRunPending { blockers.append(.mcpFollowUpRunPending) }
        if input.isComposerSubmissionInFlight { blockers.append(.composerSubmissionInFlight) }
        if input.isPreparingInitialWorktree { blockers.append(.preparingInitialWorktree) }
        if input.isChangingExecutionLocation { blockers.append(.changingExecutionLocation) }
        if input.hasDirectFollowUps { blockers.append(.directFollowUp) }
        if input.hasPendingInstructions { blockers.append(.pendingInstructions) }
        if input.hasPendingACPSteeringInstructions { blockers.append(.pendingACPSteeringInstructions) }
        if input.hasPendingClaudeSteeringInstructions { blockers.append(.pendingClaudeSteeringInstructions) }
        if input.hasPendingAutoWake { blockers.append(.pendingAutoWake) }
        if input.hasPendingSelfCompact { blockers.append(.pendingSelfCompact) }
        if input.stopInProgress { blockers.append(.stopInProgress) }
        if input.backgroundCompactionSettling { blockers.append(.backgroundCompactionSettling) }
        if input.isCandidateClosing { blockers.append(.candidateClosing) }
        if input.subscriptionAccountReadOnly { blockers.append(.targetSubscriptionReadOnly) }
        if input.providerSwitchUnconfirmed { blockers.append(.providerSwitchUnconfirmed) }
        if input.providerHandoverNeedsReview { blockers.append(.providerHandoverNeedsReview) }
        return blockers.sorted { $0.rawValue < $1.rawValue }
    }

    /// Redacted preview of the newest finished assistant message.
    ///
    /// Redaction runs before `DomainAgentSessionObservationSnapshot` applies its 280-byte cap so a
    /// secret straddling the boundary cannot survive as an unredacted truncated fragment.
    package static func latestVisibleAssistantPreview(
        items: [AgentChatItem],
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        for item in items.reversed() {
            guard item.kind == .assistant || item.kind == .assistantInline else { continue }
            guard !item.isStreaming else { continue }
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let redacted = AgentSessionLinkTextRedactor
                .redact(trimmed, homeDirectory: homeDirectory)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return redacted.isEmpty ? nil : redacted
        }
        return nil
    }
}
