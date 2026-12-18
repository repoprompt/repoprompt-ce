import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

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
        host: AgentSessionRuntimeHost
    ) async -> SubmissionResult {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return .blocked(message: "") }
        let scope = host.scope
        guard !Task.isCancelled,
              writer.scope === scope,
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
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        if AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) {
            return .blocked(message: AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message)
        }
        let availability = activation.modelAvailability ?? .current
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: availability) else {
            return .blocked(message: "\(session.selectedAgent.displayName) is currently unavailable.")
        }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity) {
            return .blocked(message: "Stopping this run…")
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return .blocked(message: CodexManagedSessionFence.blockedMessage)
        }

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
            publishesPresentation: false,
            awaitsExecutor: true
        ) else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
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

        guard !Task.isCancelled,
              scope.submissions.isCurrent(claim),
              writer.isCurrent,
              !host.route.isClosing
        else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        if AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) {
            return .blocked(message: AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message)
        }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity) {
            return .blocked(message: "Stopping this run…")
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return .blocked(message: CodexManagedSessionFence.blockedMessage)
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
                stopFence: nil,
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

    @discardableResult
    static func cancelRun(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost
    ) async -> Bool {
        let scope = host.scope
        guard writer.scope === scope,
              writer.isCurrent,
              let activation = host.workspaceActivation, activation.isCurrent,
              !host.route.isClosing
        else { return false }
        let session = writer.session
        if let start = session.composerStartCancellation,
           start.canWithdraw(on: session),
           let links = scope.linkExecution,
           let interactions = scope.installedInteractions
        {
            interactions.prepareRunCancellation(session: session, intent: .userStop, origin: .explicitStop, links: links)
            scope.execution?.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
            _ = await interactions.awaitOracleBackgroundDrain(for: session)
            return true
        }
        guard session.runState.isActive, let execution = scope.execution else { return false }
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
