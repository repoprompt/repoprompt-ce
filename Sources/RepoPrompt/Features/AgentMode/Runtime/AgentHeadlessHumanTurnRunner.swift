import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// The local composer and a shared reader must identify the same run before Stop is admitted.
struct AgentRunCancelTarget: Equatable {
    let tabID: UUID
    let expectedRunID: UUID?
    let expectedActiveAgentSessionID: UUID?
    let expectedRunAttemptID: UUID?
    let expectedPendingUserInputReceipt: CodexServerRequestReceipt?
    var expectedPendingComposerAttemptID: UUID?
    var expectedPendingComposerSession: ObjectIdentifier?

    @MainActor
    static func capture(
        tabID: UUID,
        session: AgentTabSession,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt? = nil
    ) -> Self {
        AgentRunCancelTarget(
            tabID: tabID,
            expectedRunID: session.runID,
            expectedActiveAgentSessionID: session.activeAgentSessionID,
            expectedRunAttemptID: session.activeRunAttemptID,
            expectedPendingUserInputReceipt: expectedPendingUserInputReceipt,
            expectedPendingComposerAttemptID: session.composerStartCancellation?.canWithdraw(on: session) == true
                ? session.composerStartCancellation?.attemptID : nil,
            expectedPendingComposerSession: session.composerStartCancellation?.canWithdraw(on: session) == true
                ? ObjectIdentifier(session) : nil
        )
    }
}

/// Captured with the displayed transcript, before a button schedules any asynchronous work.
struct AgentSharedTurnTarget: Equatable {
    let cancellation: AgentRunCancelTarget
    let fence: AgentRunStartStopFence
    let provider: AgentProviderKind
    let model: String
    let state: AgentSessionRunState

    @MainActor
    init(_ session: AgentTabSession) {
        cancellation = .capture(
            tabID: session.tabID, session: session,
            expectedPendingUserInputReceipt: session.pendingUserInputRequest?.receipt
        )
        fence = AgentRunStartStopFence(session: session)
        provider = session.selectedAgent
        model = session.selectedModelRaw
        state = session.runState
    }

    @MainActor
    func permitsSubmission(to session: AgentTabSession) -> Bool {
        // The new claim may install its own pending start. Its identity is checked by submissions.
        fence.permitsStart(of: session) && fence == AgentRunStartStopFence(session: session)
            && provider == session.selectedAgent && model == session.selectedModelRaw
            && cancellation.expectedRunID == session.runID
            && cancellation.expectedRunAttemptID == session.activeRunAttemptID
            && cancellation.expectedActiveAgentSessionID == session.activeAgentSessionID
            && cancellation.expectedPendingUserInputReceipt == session.pendingUserInputRequest?.receipt
            && state == session.runState && !session.terminalCommitInProgress
    }
}

/// Submits, steers, or cancels a human turn directly on a headless canonical
/// `AgentSessionRuntimeHost` (such as an independent subagent host) without
/// attaching a presenter window or creating a second session writer.
@MainActor
enum AgentHeadlessHumanTurnRunner {
    enum SubmissionResult: Equatable {
        case submitted
        case blocked(message: String)
    }

    static func submit(
        text: String,
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        peerInput: (any AgentPeerComposerInput)?
    ) async -> SubmissionResult {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return .blocked(message: "") }
        let scope = host.scope
        guard !Task.isCancelled, peerInput?.isCurrent(for: writer.session) != false,
              writer.scope === scope, writer.currentCanonicalHost === host, writer.hasDetachedCanonicalHost,
              host.workspaceActivation?.retainedCarrierSessionID == writer.identity.sessionID,
              writer.isCurrent,
              let activation = host.workspaceActivation, activation.isCurrent,
              !host.route.isClosing,
              let command = try? writer.admitCommand().get()
        else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        let session = writer.session
        guard session.hasLoadedPersistedState, !session.terminalCommitInProgress else {
            return .blocked(message: "Session is still loading. Try again in a moment.")
        }
        if let refusal = refusal(for: session, text: trimmedText, host: host) {
            return .blocked(message: refusal)
        }
        let turn = AgentSharedTurnTarget(session)
        guard let target = scope.submissions.programmaticTarget(command) else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text,
            draftOrigin: .peerWindow
        )
        guard case let .claimed(claim) = scope.submissions.claim(
            attempt,
            command: command,
            foregroundDraftCarrier: nil,
            awaitsExecutor: true
        ) else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        claim.cancellation.peerInput = peerInput
        defer { scope.submissions.release(claim) }
        guard claim.cancellation.beginExecution(), scope.submissions.isCurrent(claim) else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }

        do {
            try await host.requireComposerWorkspace(claim)
        } catch {
            if claim.cancellation.isWithdrawn { return .blocked(message: "") }
            return .blocked(
                message: (error as? LocalizedError)?.errorDescription ?? AgentSessionComposerSubmitRuntime.staleTargetMessage
            )
        }

        guard !Task.isCancelled, peerInput?.isCurrent(for: writer.session) != false,
              scope.submissions.isCurrent(claim), writer.isCurrent,
              writer.currentCanonicalHost === host, writer.hasDetachedCanonicalHost,
              host.workspaceActivation === activation, turn.permitsSubmission(to: session)
        else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        if let refusal = refusal(for: session, text: trimmedText, host: host) {
            return .blocked(message: refusal)
        }

        let bubbleWorkflow = scope.installedProviderInput?
            .resolvedSlashSkillInvocations(in: trimmedText, agentKind: session.selectedAgent)
            .first?
            .definition
            .asBubbleWorkflowDefinition()
        let userItem = AgentChatItem.user(
            trimmedText,
            sequenceIndex: session.nextSequenceIndex,
            workflow: bubbleWorkflow
        )
        let result = scope.submissions.acceptCanonicalInput(
            .init(
                row: userItem,
                message: trimmedText,
                providerTaggedFiles: [],
                restorationDraftText: trimmedText,
                followUpDraftText: trimmedText,
                steeringDraftText: trimmedText,
                workflow: nil,
                workflowMutationGeneration: nil,
                autoEffortSelection: nil,
                routerAudit: nil,
                autoEffortAudit: nil,
                repromptAudit: nil,
                steeringMessage: trimmedText,
                skipsSlashExpansion: false,
                registersLocalComposerOrigin: true,
                consumesPreparedAttachments: false,
                stopFence: turn.fence,
                providerSwitchPreparation: nil
            ),
            claim: claim,
            host: host
        )
        switch result {
        case .queued:
            return .submitted
        case let .refused(message):
            return .blocked(message: message)
        }
    }

    private static func refusal(for session: AgentTabSession, text: String, host: AgentSessionRuntimeHost) -> String? {
        if let message = session.operationAdmissionFailureMessage { return message }
        if AgentSessionLinkDeliveryReadiness.providerSwitchUnconfirmed(session) {
            return AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message
        }
        if session.pendingHandoff.providerSwitchDelivery != nil,
           !AgentSessionLinkDeliveryReadiness.providerSwitchIsInFlightOnActiveRun(session)
        {
            return AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
        }
        if AgentSessionProviderInputRuntime.nativeCodexCommand(in: text, provider: session.selectedAgent) != nil {
            return "This Codex command needs the original session composer."
        }
        let availability = host.workspaceActivation?.modelAvailability ?? .current
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: availability) else {
            return "\(session.selectedAgent.displayName) is currently unavailable."
        }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity) {
            return "Stopping this run…"
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return CodexManagedSessionFence.blockedMessage
        }
        return nil
    }

    @discardableResult
    static func cancelRun(
        target: AgentRunCancelTarget,
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost
    ) async -> Bool {
        let scope = host.scope
        guard !Task.isCancelled, writer.scope === scope, writer.hasDetachedCanonicalHost,
              writer.isCurrent, writer.currentCanonicalHost === host,
              host.workspaceActivation?.retainedCarrierSessionID == writer.identity.sessionID,
              AgentSharedTurnTarget(writer.session).cancellation == target,
              let activation = host.workspaceActivation, activation.isCurrent,
              !host.route.isClosing
        else { return false }
        let session = writer.session
        if let expected = target.expectedPendingComposerAttemptID,
           let start = session.composerStartCancellation, start.attemptID == expected,
           start.canWithdraw(on: session),
           let links = scope.linkExecution,
           let interactions = scope.installedInteractions
        {
            interactions.prepareRunCancellation(session: session, intent: .userStop, origin: .explicitStop, links: links)
            scope.execution?.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
            _ = await interactions.awaitOracleBackgroundDrain(for: session)
            return true
        }
        guard target.expectedPendingComposerAttemptID == nil, target.expectedRunID != nil,
              session.runState.isActive, let execution = scope.execution else { return false }
        await execution.cancelRun(
            tabID: session.tabID,
            session: session,
            intent: .userStop,
            completion: .terminalPublished,
            origin: .explicitStop
        )
        return true
    }
}
