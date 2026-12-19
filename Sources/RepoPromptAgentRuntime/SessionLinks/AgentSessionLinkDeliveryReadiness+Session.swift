import Foundation
import RepoPromptDomainRuntime

@MainActor
package extension AgentSessionLinkDeliveryReadiness {
    static func providerSwitchHasOwnedCarryingAttempt(_ session: AgentTabSession) -> Bool {
        guard let delivery = session.pendingHandoff.providerSwitchDelivery,
              let proof = session.pendingHandoff.providerSwitchDispatch,
              proof.binding == session.currentRestorationBindingToken,
              proof.stopFence.permitsStart(of: session),
              delivery == .ready || session.pendingHandoff.isStagedForSend else { return false }
        if let ownership = proof.runOwnership {
            return session.isCurrentRunAttempt(ownership, expectedRunID: proof.runID)
        }
        if let wakeID = proof.autoWakeID, let attempt = session.oversight.pendingAutoWake,
           attempt.wakeID == wakeID, !attempt.isPeriodic, attempt.phase == .preparingDispatch,
           attempt.physicalOutcome == .notAttempted
        { return true }
        if let claimID = proof.composerAttemptID, session.activeComposerSubmitAttempt?.id == claimID { return true }
        if let inputID = proof.acceptedInputID {
            if session.hasLocalComposerCandidate(itemID: inputID, fence: proof.stopFence) { return true }
            // Non-local producers (session-link send, MCP resident, auto/periodic wakes) leave no
            // composer candidate, and their claim can be released before the spawned run registers
            // ownership. The durably accepted row itself is the carrying attempt until then.
            return session.items.contains { $0.id == inputID }
        }
        return false
    }

    static func providerSwitchUnconfirmed(_ session: AgentTabSession) -> Bool {
        session.pendingHandoff.providerSwitchDelivery == .sending && !providerSwitchHasOwnedCarryingAttempt(session)
    }

    static func providerSwitchNeedsReview(_ session: AgentTabSession, excluding inputID: UUID? = nil) -> Bool {
        guard session.pendingHandoff.providerSwitchDelivery != nil else { return false }
        // Once the carrying dispatch is physically bound, the handover is already en route to the
        // destination; input accepted after it is ordinary traffic on that run, never staleness.
        if session.pendingHandoff.providerSwitchDispatch?.dispatchID != nil { return false }
        let ownedInputID = inputID ?? (providerSwitchHasOwnedCarryingAttempt(session) ? session.pendingHandoff.providerSwitchDispatch?.acceptedInputID : nil)
        var positions: [UUID: Int] = [:]
        var inputs: [UUID: Int] = [:]
        func record(_ id: UUID, _ sequence: Int, input: Bool) {
            positions[id] = sequence
            if input, id != ownedInputID { inputs[id] = sequence }
        }
        for turn in session.transcript.turns {
            if let request = turn.request { record(request.id, request.sequenceIndex, input: true) }
            for activity in turn.allActivities {
                record(
                    activity.id,
                    activity.sequenceIndex,
                    input: activity.itemKind == .user
                        || activity.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText
                        || activity.text == AgentChatItem.overseerCompactionRequestText
                )
            }
            for diagnostic in turn.summary?.recoveryDiagnostics ?? [] {
                record(diagnostic.id, diagnostic.sequenceIndex, input: false)
            }
        }
        for item in session.items {
            record(
                item.id,
                item.sequenceIndex,
                input: item.kind == .user
                    || item.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText
                    || item.text == AgentChatItem.overseerCompactionRequestText
            )
        }
        guard let cutoffID = session.pendingHandoff.sourceItemID else { return !inputs.isEmpty }
        guard let cutoff = positions[cutoffID] else { return true }
        return inputs.values.contains { $0 > cutoff }
    }

    static func providerSwitchIsInFlightOnActiveRun(_ session: AgentTabSession) -> Bool {
        session.pendingHandoff.providerSwitchDelivery == .sending
            && session.runState.isActive && providerSwitchHasOwnedCarryingAttempt(session)
            && session.pendingHandoff.providerSwitchDispatch?.dispatchID != nil
    }

    static func snapshot(
        session: AgentTabSession,
        endpointMatchesGrant: Bool,
        isClosing: Bool,
        ignoresComposerSubmissionInFlight: Bool = false,
        ignoresSelfCompactRequestID: UUID? = nil,
        ignoresProviderSwitchStalenessAfterAcceptance: Bool = false,
        drainingDirectSend: Bool = false
    ) -> Snapshot {
        // The head ignores its own reservation. An already dispatched wake still owns the transport.
        let sendingHead = drainingDirectSend && session.hasPendingDirectSends
        return Snapshot(
            hasLoadedPersistedState: session.hasLoadedPersistedState && !session.isAwaitingWorkspaceAdoption,
            restorationReadiness: session.qualifiedRestorationReadiness,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isClosing: isClosing,
            endpointMatchesGrant: endpointMatchesGrant,
            runStateIsActive: session.runState.isActive
                || (!ignoresComposerSubmissionInFlight && providerSwitchHasOwnedCarryingAttempt(session)),
            terminalCommitInProgress: session.terminalCommitInProgress,
            mcpFollowUpRunPending: session.mcpFollowUpRunPending,
            isComposerSubmissionInFlight: ignoresComposerSubmissionInFlight
                ? false
                : session.isComposerSubmissionInFlight,
            isPreparingInitialWorktree: session.isPreparingInitialWorktree,
            isChangingExecutionLocation: session.isChangingExecutionLocation,
            hasCancellableComposerStart: session.composerStartCancellation?.canWithdraw(on: session) == true,
            composerStartHasLaunched: session.composerStartCancellation?.allowsActiveRunStopClassification == true,
            hasDirectFollowUps: !sendingHead && session.hasPendingDirectSends,
            pendingInstructionCount: session.pendingInstructions.count,
            pendingACPSteeringCount: session.pendingACPSteeringInstructions.count,
            pendingClaudeSteeringCount: session.pendingClaudeSteeringInstructions.count,
            pendingOversightAutoWake: sendingHead
                ? session.oversight.pendingAutoWakeOwnsTransportBoundary
                : session.oversight.pendingAutoWake != nil,
            pendingSelfCompact: session.selfCompactState.blocksOverseerDelivery
                && session.selfCompactState.active?.id != ignoresSelfCompactRequestID,
            selfCompactBlocksManagedStop: session.selfCompactState.blocksManagedStop
                && session.selfCompactState.active?.id != ignoresSelfCompactRequestID,
            stopInProgress: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            backgroundCompactionSettling: session.isSettlingACPBackgroundCompaction,
            subscriptionAccountReadOnly: session.subscriptionAccountBinding.blocksProviderOperations,
            providerSwitchUnconfirmed: providerSwitchUnconfirmed(session),
            providerHandoverNeedsReview: !ignoresProviderSwitchStalenessAfterAcceptance && providerSwitchNeedsReview(session),
            hasWaitingPrompt: session.waitingPrompt != nil,
            hasPendingAskUser: session.pendingAskUser != nil,
            hasPendingUserInputRequest: session.pendingUserInputRequest != nil,
            hasPendingApproval: session.pendingApproval != nil,
            hasPendingPermissionsRequest: session.pendingPermissionsRequest != nil,
            hasPendingMCPElicitationRequest: session.pendingMCPElicitationRequest != nil,
            hasPendingApplyEditsReview: session.pendingApplyEditsReview != nil,
            hasPendingWorktreeMergeReview: session.pendingWorktreeMergeReview != nil
        )
    }

    static func periodicWakeSessionIsIdle(_ session: AgentTabSession) -> Bool {
        evaluate(snapshot: snapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )).isReady
            && session.runState != .waitingForUser
            && session.instructionContinuation == nil
            && !session.hasActiveCodexHookGateOperation
            && session.codexFallbackQueue.isEmpty
            && session.codexFallbackDispatchInFlight == nil
            && session.codexFallbackHookGateOwnerBlocker == nil
    }
}

@MainActor
package extension AgentSessionLinkObservationProjection {
    static func pendingInteractionKind(
        for session: AgentTabSession
    ) -> DomainAgentSessionLinkPendingInteractionKind? {
        if session.pendingApproval != nil { return .approval }
        if session.pendingPermissionsRequest != nil { return .permission }
        if session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil {
            return .review
        }
        if session.pendingAskUser != nil { return .question }
        if session.pendingUserInputRequest != nil || session.pendingMCPElicitationRequest != nil {
            return .input
        }
        return nil
    }

    static func linkStatus(
        for session: AgentTabSession,
        pendingInteraction: DomainAgentSessionLinkPendingInteractionKind?
    ) -> DomainAgentSessionLinkStatus {
        if pendingInteraction != nil || session.waitingPrompt != nil { return .awaitingUser }
        switch session.runState {
        case .running:
            return .running
        case .waitingForUser, .waitingForQuestion, .waitingForApproval:
            return .awaitingUser
        case .idle, .completed, .cancelled, .failed:
            return .idle
        }
    }

    static func statusProjection(for session: AgentTabSession) -> AgentSessionLinkStatusProjection {
        let pendingInteraction = pendingInteractionKind(for: session)
        return AgentSessionLinkStatusProjection(
            status: linkStatus(for: session, pendingInteraction: pendingInteraction),
            pendingInteractionKind: pendingInteraction,
            lastActivityAt: session.lastActivityAt
        )
    }

    static func laneBoard(
        for session: AgentTabSession,
        blockers: [AgentSessionLinkSendBlocker],
        subagentCounts: (running: Int, finished: Int)?,
        children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionLaneBoard {
        let runOutcome: DomainAgentSessionLaneBoard.RunOutcome = switch session.runState {
        case .idle: .none
        case .running: .running
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: .awaitingUser
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
        let revision = session.lastTerminalCommitRevision
        let stampedReason = revision.flatMap { revision -> DomainAgentRunSnapshot.FailureReason? in
            guard revision.terminalState == session.runState else { return nil }
            return revision.failureReason
        }
        let failureReason = laneFailureReason(for: session.runState, stamped: stampedReason)
        return DomainAgentSessionLaneBoard(
            runOutcome: runOutcome,
            failureReason: failureReason,
            sendBlockers: blockers.map(\.rawValue),
            subagentRunning: subagentCounts?.running ?? 0,
            subagentFinished: subagentCounts?.finished ?? 0,
            subagentCountsKnown: subagentCounts != nil, children: children
        )
    }

    static func sendReadinessInputs(
        session: AgentTabSession,
        candidate: AgentSessionLinkEndpointCandidate,
        status: DomainAgentSessionLinkStatus
    ) -> AgentSessionLinkSendReadinessInputs {
        AgentSessionLinkSendReadinessInputs(
            status: status,
            runStateIsActive: session.runState.isActive
                || AgentSessionLinkDeliveryReadiness.providerSwitchHasOwnedCarryingAttempt(session),
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            terminalCommitInProgress: session.terminalCommitInProgress,
            mcpFollowUpRunPending: session.mcpFollowUpRunPending,
            isComposerSubmissionInFlight: session.isComposerSubmissionInFlight,
            isPreparingInitialWorktree: session.isPreparingInitialWorktree,
            isChangingExecutionLocation: session.isChangingExecutionLocation,
            hasDirectFollowUps: session.hasPendingDirectSends,
            hasPendingInstructions: !session.pendingInstructions.isEmpty,
            hasPendingACPSteeringInstructions: !session.pendingACPSteeringInstructions.isEmpty,
            hasPendingClaudeSteeringInstructions: !session.pendingClaudeSteeringInstructions.isEmpty,
            hasPendingAutoWake: session.oversight.pendingAutoWake != nil,
            hasPendingSelfCompact: session.selfCompactState.blocksOverseerDelivery,
            stopInProgress: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            backgroundCompactionSettling: session.isSettlingACPBackgroundCompaction,
            isCandidateClosing: candidate.isClosing,
            subscriptionAccountReadOnly: session.subscriptionAccountBinding.blocksProviderOperations,
            providerSwitchUnconfirmed: AgentSessionLinkDeliveryReadiness.providerSwitchUnconfirmed(session),
            providerHandoverNeedsReview: AgentSessionLinkDeliveryReadiness.providerSwitchNeedsReview(session)
        )
    }

    static func latestVisibleAssistantPreview(for session: AgentTabSession) -> String? {
        latestVisibleAssistantPreview(items: session.items)
    }

    static func observationSnapshot(
        for session: AgentTabSession,
        candidate: AgentSessionLinkEndpointCandidate,
        subagentCounts: (running: Int, finished: Int)?,
        children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionObservationSnapshot {
        let projection = statusProjection(for: session)
        let blockers = sendBlockers(sendReadinessInputs(
            session: session,
            candidate: candidate,
            status: projection.status
        ))
        return DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID,
            displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName,
            status: projection.status,
            board: laneBoard(
                for: session,
                blockers: blockers,
                subagentCounts: subagentCounts, children: children
            ),
            idleForSend: blockers.isEmpty,
            waitingOn: session.oversight.waitingOn,
            pendingInteractionKind: projection.pendingInteractionKind,
            pendingApprovalID: session.pendingApproval?.id,
            latestVisibleAssistantPreview: latestVisibleAssistantPreview(for: session),
            visibleRowCount: session.transcriptCanonicalVisibleRowCount,
            lastActivityAt: session.lastActivityAt,
            context: session.observationContextLoad
        )
    }

    static func runFacts(
        for session: AgentTabSession,
        capturedStatus: DomainAgentSessionLinkStatus
    ) -> AgentRunQuietFacts? {
        guard session.permitsBoundOperationAndSave else { return nil }
        // The published status, not a later mutable runState, chooses the cutoff.
        let state: AgentSessionRunState = switch capturedStatus {
        case .idle: .idle
        case .running: .running
        case .awaitingUser: .waitingForUser
        }
        guard let facts = session.quietRunFacts(capturedState: state) else { return nil }
        let instructionWait = session.runState == .waitingForUser
            && session.instructionContinuation != nil && session.instructionWaitID != nil
        return AgentRunQuietFacts(
            settledThrough: facts.settledThrough,
            ordinaryThrough: facts.ordinaryThrough,
            supplementalNeedsUser: session.pendingCodexHookReview != nil || instructionWait
        )
    }
}
