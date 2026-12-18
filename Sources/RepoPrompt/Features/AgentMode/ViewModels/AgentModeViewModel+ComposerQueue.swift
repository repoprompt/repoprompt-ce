import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentTabSession {
    func userQueuedComposerMessages(canPromoteUnreserved: Bool) -> [AgentQueuedComposerMessageProps] {
        pendingInstructions.compactMap { instruction in
            guard let turn = instruction.queuedTurn else { return nil }
            return AgentQueuedComposerMessageProps(
                id: turn.id, displayText: turn.displayText, attachmentCount: turn.attachments.count, taggedFileCount: turn.tags.count,
                workflowName: turn.workflow?.displayName, isReserved: terminalCommitInProgress || mcpFollowUpRunPending,
                canPromoteNow: canPromoteUnreserved && turn.attachments.isEmpty
            )
        }
    }
}

extension AgentModeViewModel {
    enum QueueComposerMessageResult: Equatable {
        case queued
        case notEligible
        case refused(message: String)
    }

    private func canEditQueue(_ session: TabSession) -> Bool {
        guard !runtimeSessionStore.isRetiring, !runtimeSessionStore.hasReleasedWriterClaims else { return false }
        let rewrite = repromptOperations[session.tabID]?.phase
        return rewrite?.isBusy != true && rewrite != .clarifying
            && !session.isComposerSubmissionInFlight && !session.terminalCommitInProgress
            && !session.mcpFollowUpRunPending && !session.isPreparingInitialWorktree
            && !session.isChangingExecutionLocation && !session.bindingTransitionInProgress
            && !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
            && session.operationAdmissionFailureMessage == nil && session.pendingHandoff.providerSwitchDelivery == nil
    }

    func canQueueComposerMessage(for session: TabSession) -> Bool {
        guard canEditQueue(session), session.runState.isActive else { return false }
        if session.runState == .waitingForUser {
            guard runtimeSessionStore.linkExecution?.inputRouting(
                for: session, hasImages: !session.pendingFileAttachments.isEmpty
            ).composer == .followUp else { return false }
        }
        if session.selectedAgent == .codexExec {
            return !session.isCodexComputerUseArmed && session.codexControllerFeatureState?.computerUseEnabled != true
                && !codexCoordinator.isCodexCompactionInFlight(session: session)
        }
        return session.selectedAgent.usesClaudeNativeRuntime
            || (session.selectedAgent.acpProviderID != nil && session.acpController != nil)
    }

    func canPromoteQueuedComposerMessage(for session: TabSession) -> Bool {
        guard !session.pendingInstructions.isEmpty, canEditQueue(session),
              !runtimeSessionStore.continuation.hasPendingStarts(for: session),
              let links = runtimeSessionStore.linkExecution else { return false }
        switch links.inputRouting(for: session, hasImages: false).composer {
        case .start, .steer, .waitingInstruction: return true
        case .codex: return !session.runState.isActive || (session.runState == .running && canQueueComposerMessage(for: session))
        case .restartClaudeForImages, .followUp: return false
        }
    }

    private func publishQueueChange(_ session: TabSession) {
        session.isDirty = true
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: session.tabID)
        requestUIRefresh(tabID: session.tabID, urgent: true)
    }

    /// Enqueues the composer's current input onto the session's existing turn-boundary queue
    /// without materializing a `.user` transcript row until dispatch.
    @discardableResult
    func enqueueComposerMessage(
        tabID: UUID,
        rawDraftSnapshot: String? = nil,
        onlyForFollowUp: Bool = false
    ) -> QueueComposerMessageResult {
        guard let session = sessions[tabID] else { return .notEligible }
        let files = session.pendingFileAttachments
        let taggedFiles = session.pendingTaggedFileAttachments
        if onlyForFollowUp {
            guard !files.isEmpty || !taggedFiles.isEmpty || session.pendingInstructions.contains(where: { $0.queuedTurn != nil }),
                  runtimeSessionStore.linkExecution?.inputRouting(for: session, hasImages: !files.isEmpty).composer == .followUp
            else { return .notEligible }
        }
        if session.selectedAgent == .codexExec,
           session.runState.isActive,
           session.codexControllerFeatureState?.computerUseEnabled == true
        {
            return .refused(message: "Computer Use sessions cannot queue follow-up turns.")
        }
        if session.hasDraftIntake {
            return .refused(message: "Wait for the attachment to finish importing before queueing this message.")
        }
        guard canQueueComposerMessage(for: session) else {
            return onlyForFollowUp ? .refused(message: "Cannot queue this message right now. Your draft is unchanged.") : .notEligible
        }
        if let reason = composerSubmitDisabledReason(tabID: tabID, session: session) {
            return .refused(message: reason)
        }

        let rawDraft = rawDraftSnapshot ?? draftRuntime.text(for: tabID)
        let trimmedText = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !files.isEmpty, session.selectedAgent == .codexExec {
            return .refused(
                message: "Queued messages can't include file attachments yet. Send them after this turn finishes."
            )
        }
        guard !trimmedText.isEmpty || !files.isEmpty || !taggedFiles.isEmpty || session.selectedWorkflow != nil else {
            return .notEligible
        }
        if let nativeSlash = resolvedNativeSlashCommand(in: trimmedText, session: session) {
            return .refused(
                message: "Run /\(nativeSlash.command.rawValue) after the current turn finishes."
            )
        }
        let activeWorkflow = session.selectedWorkflow
        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: runtimeHost.effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) {
            return .refused(message: reason.message)
        }
        if let validationFailure = validateSlashSkillUsage(
            in: trimmedText,
            activeWorkflow: activeWorkflow,
            agentKind: session.selectedAgent
        ), case let .blocked(message) = validationFailure {
            return .refused(message: message)
        }

        let composedBaseText = composeOrdinaryUserTurnText(
            trimmedText,
            computerUseArmed: false,
            includesInterview: false,
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
        )
        let workflowGeneration = session.userWorkflowSelectionMutationGeneration

        let turn = AgentQueuedComposerTurn(
            displayText: trimmedText, attachments: files, tags: taggedFiles, workflow: activeWorkflow, workflowGeneration: workflowGeneration
        )
        session.pendingInstructions.append(.init(
            providerText: composedBaseText, localDraftText: rawDraft, stopFence: AgentRunStartStopFence(session: session),
            skipsSlashExpansion: activeWorkflow != nil, queuedTurn: turn
        ))
        session.composerState.recoveredQueue.removeAll()
        session.noteAcceptedTaskInput()
        let fileIDs = Set(files.map(\.id))
        let tagIDs = Set(taggedFiles.map(\.id))
        session.pendingFileAttachments.removeAll { fileIDs.contains($0.id) }
        session.pendingTaggedFileAttachments.removeAll { tagIDs.contains($0.id) }
        if session.userWorkflowSelectionMutationGeneration == workflowGeneration {
            session.selectedWorkflow = nil
            if currentTabID == tabID { selectedWorkflow = nil }
        }
        if sessions[tabID] === session, session.draftText.utf8.elementsEqual(rawDraft.utf8) {
            storeDraftText(for: tabID, "")
        }
        publishQueueChange(session)
        return .queued
    }

    /// Cancels an unreserved queued composer message and restores its draft, tagged files,
    /// and generation-matched workflow back into the composer.
    @discardableResult
    func cancelQueuedComposerMessage(tabID: UUID, id: UUID) -> Bool {
        guard let session = sessions[tabID], canEditQueue(session),
              let index = session.pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }),
              session.pendingInstructions[index].stopFence?.binding == session.persistentSessionBindingIdentity,
              let turn = session.pendingInstructions[index].queuedTurn else { return false }
        let instruction = session.pendingInstructions.remove(at: index)
        draftRuntime.restoreRejectedSubmission(
            session: session, draftText: turn.restorationText(for: session, draft: instruction.localDraftText ?? ""), attachments: turn.attachments, taggedFiles: turn.tags,
            workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration, message: "Returned queued message to the composer"
        )
        if !turn.attachments.isEmpty, sessions[tabID] === session,
           instruction.stopFence?.binding == session.persistentSessionBindingIdentity
        {
            AgentSessionDraftRuntime.preserveQueuedEditor(session)
        }
        if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
        publishQueueChange(session)
        return true
    }

    /// Send the captured input through the same steering route as Return, without consuming a newer draft.
    func promoteQueuedComposerMessageToSteer(tabID: UUID, id: UUID) -> UserTurnSubmissionResult {
        guard let session = sessions[tabID], canPromoteQueuedComposerMessage(for: session),
              let target = makeComposerSubmitTarget(tabID: tabID, session: session),
              let instruction = session.pendingInstructions.first(where: { $0.queuedTurn?.id == id }),
              instruction.stopFence?.permitsStart(of: session) == true,
              let turn = instruction.queuedTurn, let raw = instruction.localDraftText
        else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        guard turn.attachments.isEmpty else {
            return .blocked(message: "Messages with files wait for the current turn to finish.")
        }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: raw
        )
        guard case let .claimed(claim) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
            return .blocked(message: "Another submission is already in progress.")
        }
        guard let index = session.pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }) else {
            releaseComposerSubmitClaim(claim)
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        session.pendingInstructions.remove(at: index)

        @MainActor func finish(_ result: UserTurnSubmissionResult) {
            releaseComposerSubmitClaim(claim)
            guard sessions[tabID] === session, instruction.stopFence?.binding == session.persistentSessionBindingIdentity else { return }
            if case .blocked = result, !draftRuntime.recoverRetiringTurn(instruction, for: session) {
                draftRuntime.restoreRejectedSubmission(
                    session: session, draftText: turn.restorationText(for: session, draft: raw), attachments: [], taggedFiles: turn.tags,
                    workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration, message: "Queued message could not be sent"
                )
                if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
            }
            publishQueueChange(session)
        }

        var scheduled = false
        let result = submitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: turn.displayText, attachmentsToSend: [],
            taggedFilesToSend: turn.tags, activeWorkflow: turn.workflow, rawDraftText: raw, composerOrigin: .localComposer,
            restorationSelectedWorkflow: turn.workflow, restorationSelectedWorkflowMutationGeneration: turn.workflowGeneration,
            stopFence: instruction.stopFence, remoteInterviewFirst: false, providerSwitchClaim: claim, consumesComposerState: false,
            scheduledProviderSwitchSubmission: { task in
                scheduled = true
                Task { @MainActor in
                    let outcome = await task.value
                    finish(outcome)
                }
            }
        )
        if !scheduled { finish(result) }
        return result
    }
}
