import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    // MARK: - User Interaction

    func hasCurrentRunCatalogRouteTokenInCurrentMCPServer(
        _ token: AgentSessionLinkRunCatalogRouteToken,
        tabID: UUID
    ) -> Bool {
        mcpRuntime.hasCurrentRunCatalogRouteToken(token, tabID: tabID)
    }

    /// Submit a user message to the agent
    func submitUserMessage(_ text: String) {
        _ = submitUserTurn(text: text)
    }

    @discardableResult
    func submitUserTurn(text: String) -> UserTurnSubmissionResult {
        guard let tabID = currentTabID else {
            return .blocked(message: "")
        }
        return submitUserTurn(text: text, tabID: tabID)
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(text: String) async -> UserTurnSubmissionResult {
        guard let sourceTabID = currentTabID else {
            return .blocked(message: "")
        }
        guard let target = makeComposerSubmitTarget(tabID: sourceTabID, session: sessions[sourceTabID]) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnCreatingSessionIfNeeded(text: text, target: target)
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(
        text: String,
        target: AgentComposerSubmitTarget,
        draftOrigin: AgentComposerSubmitAttempt.DraftOrigin = .session,
        peerInput: (any AgentPeerComposerInput)? = nil,
        createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text, draftOrigin: draftOrigin
        )
        switch claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) {
        case let .claimed(claim):
            if draftOrigin == .peerWindow { claim.cancellation.peerInput = peerInput }
            return await executeComposerSubmitAttempt(
                text: text,
                claim: claim,
                createAndActivateSessionTab: createAndActivateSessionTab
            )
        case .rejected:
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
    }

    @discardableResult
    func executeComposerSubmitAttempt(
        text: String,
        claim: AgentComposerSubmitClaim,
        createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        // The reviewed composer is the fresh claim snapshot; command/workflow classification
        // still belongs to the original pre-rewrite message, never to generated slash-like text.
        let text = repromptDispatchOriginals[claim.attempt.id] ?? text
        let target = claim.attempt.target
        let claimedSourceSession = claim.sourceSession
        let repromptRecoveryID = repromptUIStore.recoveries[target.tabID]?.id
        // A presented handoff owns restoration even if it is cancelled while this executor awaits.
        let presentedHandoffOwnsRecovery = ui.composer.pendingSubmissions[claim.attempt.id] != nil
        var approvedBriefForRecovery: String?
        var submittedApprovedBrief = false
        // Even a late, already-withdrawn executor must acknowledge its original producer.
        defer { releaseComposerSubmitClaim(claim) }
        guard claim.cancellation.beginExecution(), claim.scope.submissions.isCurrent(claim) else {
            clearRepromptSubmissionState(claimID: claim.attempt.id)
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        defer {
            if !presentedHandoffOwnsRecovery, let approvedBriefForRecovery, !submittedApprovedBrief {
                repromptUIStore.recoveries[target.tabID] = .init(
                    text: approvedBriefForRecovery, originalDraft: repromptDispatchOriginals[claim.attempt.id] ?? claim.attempt.rawDraftSnapshot,
                    reason: "The approved turn could not be submitted.",
                    draftAtInvalidation: draftRuntime.text(for: target.tabID), requiresDecision: true
                )
            }
            if submittedApprovedBrief, repromptUIStore.recoveries[target.tabID]?.id == repromptRecoveryID {
                repromptUIStore.recoveries[target.tabID]?.requiresDecision = false
                repromptUIStore.recoveries[target.tabID]?.bypassesPreparation = false
            }
            clearRepromptSubmissionState(claimID: claim.attempt.id)
        }

        switch target.route {
        case .existingAgentSession:
            // A canonical command already proved that its writer is restored. Going back
            // through the active window here could adopt a successor or refuse on detach.
            let preparedSession = if claim.canonicalHost != nil {
                claimedSourceSession
            } else {
                await ensureSessionReady(tabID: target.tabID)
            }
            guard preparedSession === claimedSourceSession, claim.ownsInput(to: preparedSession)
            else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let host = claim.canonicalHost {
                do {
                    try await host.requireComposerWorkspace(claim)
                } catch {
                    if claim.cancellation.isWithdrawn { return .blocked(message: "") }
                    return .blocked(message: (error as? LocalizedError)?.errorDescription ?? Self.staleComposerSubmitTargetMessage)
                }
            }
            guard claim.cancellation.peerInput?.isCurrent(for: preparedSession) != false else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let message = preparedSession.operationAdmissionFailureMessage {
                return .blocked(message: message)
            }
            if claim.canonicalHost == nil, let rejectionReason = submitTargetRejectionReason(
                target,
                session: preparedSession,
                validateSubmissionToken: false
            ) {
                logRejectedSubmitTarget(target, session: preparedSession, reason: rejectionReason)
                resyncAfterRejectedSubmitTarget(target)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if repromptDispatchTexts[claim.attempt.id] != nil, let blocked = preflightInitialUserTurn(text: text, session: preparedSession, draftOrigin: claim.attempt.draftOrigin) {
                return blocked
            }
            let repromptedText = repromptDispatchTexts[claim.attempt.id]
            approvedBriefForRecovery = repromptedText
            let pendingState = Self.pendingUserTurnState(from: preparedSession)
            guard let initialLocation = target.expectedInitialStartLocation,
                  initialLocation != .local,
                  pendingState.initialStartLocation == initialLocation
            else {
                let result = await submitClaimedComposerUserTurn(
                    text: text,
                    claim: claim,
                    session: preparedSession,
                    destinationTabID: target.tabID,
                    repromptedText: repromptedText
                )
                if result == .submitted {
                    submittedApprovedBrief = true
                    clearComposerDraftIfUnchanged(for: claim)
                }
                return result
            }
            let sourceSnapshot = FirstSendSourceSnapshot(
                session: preparedSession,
                fallbackSelectedAgent: selectedAgent,
                fallbackSelectedModelRaw: selectedModelRaw,
                fallbackSelectedReasoningEffortRaw: selectedReasoningEffortRaw,
                fallbackAutoEditEnabled: autoEditEnabled
            )
            claim.cancellation.ownsInitialPreparation(on: preparedSession)
            preparedSession.isPreparingInitialWorktree = true
            syncComposerUIState(tabID: target.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
            defer {
                preparedSession.isPreparingInitialWorktree = false
                if target.tabID == currentTabID {
                    syncComposerUIState(tabID: target.tabID)
                    ui.statusPills.update(makeStatusPillsSnapshot())
                }
            }
            if let blocked = preflightInitialUserTurn(text: text, session: preparedSession, draftOrigin: claim.attempt.draftOrigin) {
                return blocked
            }
            do {
                try await prepareInitialExecutionLocation(initialLocation, for: preparedSession) {
                    !Task.isCancelled
                        && self.composerSubmitRuntime.isCurrent(claim)
                        && self.sessions[target.tabID] === preparedSession
                        && self.composerSourceAgentSessionID(
                            tabID: target.tabID,
                            session: preparedSession
                        ) == target.expectedSourceAgentSessionID
                        && sourceSnapshot.matches(self.sessions[target.tabID])
                        && Self.pendingUserTurnState(from: preparedSession) == pendingState
                }
            } catch {
                return .blocked(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            guard composerSourceAgentSessionID(tabID: target.tabID, session: preparedSession)
                == target.expectedSourceAgentSessionID
            else {
                logRejectedSubmitTarget(target, session: preparedSession, reason: "agent_session_id_mismatch")
                resyncAfterRejectedSubmitTarget(target)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard !Task.isCancelled,
                  composerSubmitRuntime.isCurrent(claim),
                  sessions[target.tabID] === preparedSession,
                  sourceSnapshot.matches(sessions[target.tabID]),
                  Self.pendingUserTurnState(from: preparedSession) == pendingState
            else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let blocked = preflightInitialUserTurn(text: text, session: preparedSession, draftOrigin: claim.attempt.draftOrigin) {
                return blocked
            }
            preparedSession.pendingInitialStartLocation = .local
            if target.tabID == currentTabID {
                applySessionToBindings(preparedSession)
            }
            let result = await submitClaimedComposerUserTurn(
                text: text,
                claim: claim,
                session: preparedSession,
                destinationTabID: target.tabID,
                repromptedText: repromptedText
            )
            if result == .submitted {
                submittedApprovedBrief = true
                clearComposerDraftIfUnchanged(for: claim)
            }
            return result
        case .createAgentSessionFromSourceTab:
            let sourceSession = claimedSourceSession
            if repromptDispatchTexts[claim.attempt.id] != nil, let blocked = preflightInitialUserTurn(text: text, session: sourceSession) {
                return blocked
            }
            let repromptedText = repromptDispatchTexts[claim.attempt.id]
            approvedBriefForRecovery = repromptedText
            if createAndActivateSessionTab == nil, let draft = claim.foregroundDraftCarrier, let host = claim.canonicalHost {
                let result = await sendFromForegroundDraft(text, repromptedText: repromptedText, claim: claim, host: host, draft: draft)
                if result == .submitted {
                    submittedApprovedBrief = true
                    clearComposerDraftIfUnchanged(for: claim)
                }
                return result
            }
            let sourceSnapshot = FirstSendSourceSnapshot(
                session: sourceSession,
                fallbackSelectedAgent: selectedAgent,
                fallbackSelectedModelRaw: selectedModelRaw,
                fallbackSelectedReasoningEffortRaw: selectedReasoningEffortRaw,
                fallbackAutoEditEnabled: autoEditEnabled
            )
            let pendingState = Self.pendingUserTurnState(from: sourceSession)
            let preparesExecutionLocation = pendingState.initialStartLocation != .local
            if preparesExecutionLocation {
                claim.cancellation.ownsInitialPreparation(on: sourceSession)
                sourceSession.isPreparingInitialWorktree = true
                syncComposerUIState(tabID: target.tabID)
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
            defer {
                if preparesExecutionLocation {
                    sourceSession.isPreparingInitialWorktree = false
                    if target.tabID == currentTabID {
                        syncComposerUIState(tabID: target.tabID)
                        ui.statusPills.update(makeStatusPillsSnapshot())
                    }
                }
            }
            let newTabID = if let createAndActivateSessionTab {
                await createAndActivateSessionTab()
            } else {
                await self.createAndActivateSessionTab(composerClaim: claim)
            }
            guard let destinationTabID = newTabID else {
                return .blocked(message: "Failed to create a new agent session.")
            }
            guard !Task.isCancelled,
                  composerSubmitRuntime.isCurrent(claim)
            else {
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard sessions[target.tabID] === sourceSession else {
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let rejectionReason = submitTargetRejectionReason(
                target,
                session: sourceSession,
                validateSubmissionToken: false
            ) {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejectionReason)
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard composerSubmitRuntime.isCurrent(claim),
                  sourceSnapshot.matches(sessions[target.tabID])
            else {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: "source_pending_state_changed")
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            guard destinationTabID != target.tabID else {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: "invalid_first_send_destination")
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: "Failed to create a new agent session.")
            }
            let destinationSession = session(for: destinationTabID)
            guard isFreshFirstSendDestination(destinationSession),
                  claim.cancellation.destination === destinationSession || composerSubmitRuntime.alias(claim, to: destinationSession)
            else {
                logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: "invalid_first_send_destination")
                resyncAfterRejectedSubmitTarget(target)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: "Failed to create a new agent session.")
            }
            movePendingComposerSubmission(claim, to: destinationTabID)
            if preparesExecutionLocation {
                claim.cancellation.ownsInitialPreparation(on: destinationSession)
                destinationSession.isPreparingInitialWorktree = true
                syncComposerUIState(tabID: destinationTabID)
            }
            defer {
                if preparesExecutionLocation {
                    destinationSession.isPreparingInitialWorktree = false
                    if destinationTabID == currentTabID {
                        syncComposerUIState(tabID: destinationTabID)
                    }
                }
            }
            sourceSnapshot.applySessionSettings(to: destinationSession)
            if !pendingState.isEmpty {
                installPendingUserTurnState(pendingState, on: destinationSession)
            }
            if let blocked = preflightInitialUserTurn(text: text, session: destinationSession) {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return blocked
            }
            if preparesExecutionLocation {
                do {
                    try await prepareInitialExecutionLocation(pendingState.initialStartLocation, for: destinationSession) {
                        !Task.isCancelled
                            && self.composerSubmitRuntime.isCurrent(claim)
                            && self.sessions[destinationTabID] === destinationSession
                            && self.sessions[target.tabID] === sourceSession
                            && sourceSnapshot.matches(self.sessions[target.tabID])
                            && Self.pendingUserTurnState(from: destinationSession) == pendingState
                    }
                } catch {
                    clearPendingUserTurnState(on: destinationSession)
                    await discardFreshFirstSendDestinationIfPossible(
                        destinationTabID,
                        claim: claim
                    )
                    return .blocked(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
            guard !Task.isCancelled,
                  composerSubmitRuntime.isCurrent(claim),
                  sessions[destinationTabID] === destinationSession,
                  sessions[target.tabID] === sourceSession,
                  sourceSnapshot.matches(sessions[target.tabID]),
                  Self.pendingUserTurnState(from: destinationSession) == pendingState
            else {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            if let blocked = preflightInitialUserTurn(text: text, session: destinationSession) {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(destinationTabID, claim: claim)
                return blocked
            }
            destinationSession.pendingInitialStartLocation = .local
            if destinationTabID == currentTabID {
                applySessionToBindings(destinationSession)
            }
            let result = await submitClaimedComposerUserTurn(
                text: text,
                claim: claim,
                session: destinationSession,
                destinationTabID: destinationTabID,
                repromptedText: repromptedText
            )
            guard result == .submitted else {
                clearPendingUserTurnState(on: destinationSession)
                await discardFreshFirstSendDestinationIfPossible(
                    destinationTabID, claim: claim
                )
                return result
            }
            submittedApprovedBrief = true
            clearPendingUserTurnState(on: sourceSession)
            clearComposerDraftIfUnchanged(for: claim)
            return result
        }
    }

    /// Local consent belongs to the validated destination, not the source tab that
    /// supplied the draft. Raw MCP/delivered submissions never pass through this seam.
    func submitClaimedComposerUserTurn(
        text: String,
        claim: AgentComposerSubmitClaim,
        session: TabSession,
        destinationTabID: UUID,
        repromptedText: String? = nil
    ) async -> UserTurnSubmissionResult {
        movePendingComposerSubmission(claim, to: destinationTabID)
        guard claim.ownsInput(to: session) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        if let invocation = resolvedNativeSlashCommand(in: text, session: session),
           invocation.command == .computerUse,
           !CodexComputerUseWorkflow.isOffCommand(argumentsText: invocation.argumentsText)
        {
            if let message = await armComputerUseForLocalUser(session: session, inputIsCurrent: { claim.ownsInput(to: session) }) {
                return .blocked(message: message)
            }
            guard claim.ownsInput(to: session) else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
        }
        if session.pendingHandoff.providerSwitchDelivery != nil {
            // Routing already excludes pending handoffs. Keep ordinary effort policy, then await
            // pending-switch composition while the existing composer owner retains its draft.
            let judgingText = Self.automationJudgingText(original: text, reprompted: repromptedText)
            let effortPolicy = autoEffortTurnPolicy(for: claim.canonicalHost)
            let choice = modelRouterSettingsStore.autoEffortEnabled()
                ? await effortPolicy.chooseAutoEffortForUserTurn(text: judgingText, session: session, workflow: session.selectedWorkflow, isRepromptReplacement: repromptedText != nil, isCurrent: {
                    claim.ownsInput(to: session)
                }) : nil
            guard claim.ownsInput(to: session) else {
                return .blocked(message: Self.staleComposerSubmitTargetMessage)
            }
            var pending: Task<UserTurnSubmissionResult, Never>?
            let immediate = submitUserTurn(
                text: text, tabID: destinationTabID, rawDraftText: claim.attempt.rawDraftSnapshot,
                composerOrigin: .localComposer, autoEffortSelection: choice?.selection, autoEffortAudit: choice?.audit,
                repromptedText: repromptedText,
                repromptAudit: repromptAuditForClaim(
                    claim,
                    judgedText: choice?.audit.judgmentRequested == true
                        ? (repromptedText.map { $0.count <= 4000 } == true ? .approved : .originalFallback) : nil
                ),
                providerSwitchClaim: claim, scheduledProviderSwitchSubmission: { pending = $0 }
            )
            let result: UserTurnSubmissionResult = if let pending {
                await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
            } else {
                immediate
            }
            if result == .submitted, let selection = choice?.selection {
                effortPolicy.recordSubmittedAutoEffort(selection, for: session)
            }
            return result
        }
        let original = repromptDispatchOriginals[claim.attempt.id] ?? claim.attempt.rawDraftSnapshot
        let autoWorkflow = original.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
            ? nil
            : await chooseAutoWorkflow(
                text: Self.automationJudgingText(original: original, reprompted: repromptedText),
                claim: claim, session: session
            )
        guard !Task.isCancelled, claim.ownsInput(to: session) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnAfterFreshTaskRouting(
            text: text,
            claim: claim,
            session: session,
            destinationTabID: destinationTabID,
            autoWorkflow: autoWorkflow,
            repromptedText: repromptedText,
            precomputedRouting: repromptSpeculations[claim.attempt.id]
        )
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(
        text: String,
        sourceTabID: UUID,
        createAndActivateSessionTab: @escaping () async -> UUID?
    ) async -> UserTurnSubmissionResult {
        guard let target = makeComposerSubmitTarget(tabID: sourceTabID, session: sessions[sourceTabID]) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnCreatingSessionIfNeeded(
            text: text,
            target: target,
            createAndActivateSessionTab: createAndActivateSessionTab
        )
    }

    @MainActor
    private struct FirstSendSourceSnapshot {
        let sourceSessionExisted: Bool
        let selectedAgent: AgentProviderKind
        let selectedModelRaw: String
        let selectedReasoningEffortRaw: String?
        let acpModelParameterSelections: [ACPModelParameterSelection]
        let autoEditEnabled: Bool
        let selectedWorkflow: AgentWorkflowDefinition?
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let initialStartLocation: InitialStartLocation

        init(
            session: TabSession?,
            fallbackSelectedAgent: AgentProviderKind,
            fallbackSelectedModelRaw: String,
            fallbackSelectedReasoningEffortRaw: String?,
            fallbackAutoEditEnabled: Bool
        ) {
            sourceSessionExisted = session != nil
            selectedAgent = session?.selectedAgent ?? fallbackSelectedAgent
            selectedModelRaw = session?.selectedModelRaw ?? fallbackSelectedModelRaw
            selectedReasoningEffortRaw = session?.selectedReasoningEffortRaw ?? fallbackSelectedReasoningEffortRaw
            acpModelParameterSelections = session?.acpModelParameterSelections ?? []
            autoEditEnabled = session?.autoEditEnabled ?? fallbackAutoEditEnabled
            selectedWorkflow = session?.selectedWorkflow
            attachments = session?.pendingFileAttachments ?? []
            taggedFileAttachments = session?.pendingTaggedFileAttachments ?? []
            initialStartLocation = session?.pendingInitialStartLocation ?? .local
        }

        func matches(_ session: TabSession?) -> Bool {
            guard let session else { return !sourceSessionExisted }
            guard sourceSessionExisted else { return false }
            return selectedAgent == session.selectedAgent
                && selectedModelRaw == session.selectedModelRaw
                && selectedReasoningEffortRaw == session.selectedReasoningEffortRaw
                && acpModelParameterSelections == session.acpModelParameterSelections
                && autoEditEnabled == session.autoEditEnabled
                && selectedWorkflow == session.selectedWorkflow
                && attachments == session.pendingFileAttachments
                && taggedFileAttachments == session.pendingTaggedFileAttachments
                && initialStartLocation == session.pendingInitialStartLocation
        }

        func applySessionSettings(to session: TabSession) {
            session.selectedAgent = selectedAgent
            session.selectedModelRaw = selectedModelRaw
            session.selectedReasoningEffortRaw = selectedReasoningEffortRaw
            session.acpModelParameterSelections = acpModelParameterSelections
            session.autoEditEnabled = autoEditEnabled
        }
    }

    func isFreshFirstSendDestination(_ session: TabSession) -> Bool {
        session.isEmptyFirstSendDestination
            && session.selectedWorkflow == nil
    }

    func preflightInitialUserTurn(
        text: String, session: TabSession, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin = .session
    ) -> UserTurnSubmissionResult? {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = draftOrigin.usesSessionAttachments ? session.pendingFileAttachments : []
        let taggedFiles = draftOrigin.usesSessionAttachments ? session.pendingTaggedFileAttachments : []
        guard !trimmedText.isEmpty || !attachments.isEmpty || !taggedFiles.isEmpty else {
            return .blocked(message: "")
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: agentAvailabilityContext) else {
            return .blocked(message: unavailableAgentMessage(for: session.selectedAgent))
        }
        let workflow = session.selectedWorkflow
        if let workflow, resolvedNativeSlashCommand(in: trimmedText, session: session) == nil,
           case let .unavailable(reason) = effectiveWorkflowAvailability(for: workflow, session: session)
        {
            return .blocked(message: reason.message)
        }
        if let nativeSlashCommand = resolvedNativeSlashCommand(in: trimmedText, session: session),
           let validationFailure = validateNativeSlashCommandUsage(
               nativeSlashCommand,
               session: session,
               attachments: attachments,
               taggedFiles: taggedFiles,
               activeWorkflow: workflow,
               deferComputerUseRuntimeCheckUntilArming: true
           )
        {
            return validationFailure
        }
        if resolvedNativeSlashCommand(in: trimmedText, session: session) == nil,
           let validationFailure = validateSlashSkillUsage(in: trimmedText, activeWorkflow: workflow, agentKind: session.selectedAgent)
        {
            return validationFailure
        }
        return nil
    }

    private typealias InitialNewWorktreePreparationError = AgentSessionWorktreeRuntime.InitialPreparationError

    private func prepareInitialExecutionLocation(
        _ choice: InitialStartLocation,
        for session: TabSession,
        validating operationIsCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        guard let sessionID = session.activeAgentSessionID,
              let workspaceManager,
              let workspace = workspaceManager.activeWorkspace,
              workspace.repoPaths.first != nil,
              promptManager != nil
        else {
            throw InitialNewWorktreePreparationError.unavailable(
                "Execution location requires an active Git-backed project workspace. Select Work locally or open a Git workspace."
            )
        }
        guard !Task.isCancelled,
              isReadyForInitialNewWorktreeCommit(session),
              operationIsCurrent()
        else {
            throw InitialNewWorktreePreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
        }
        func originIsCurrent() -> Bool {
            !Task.isCancelled && isReadyForInitialNewWorktreeCommit(session) && operationIsCurrent()
        }
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            admission = try await admitWorktreeTransition(forSessionID: sessionID)
        } catch {
            guard originIsCurrent() else {
                throw InitialNewWorktreePreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
            }
            throw error
        }
        guard originIsCurrent() else {
            throw InitialNewWorktreePreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
        }
        try await admission.command.writer.scope.worktrees.prepareInitialExecutionLocation(
            choice, admission: admission, sessionName: resolvedSessionDisplayName(for: session.tabID),
            operationIsCurrent: operationIsCurrent,
            revalidateResources: { try await admission.resources.validatePlacement?() }
        )
    }

    private func isReadyForInitialNewWorktreeCommit(_ session: TabSession) -> Bool {
        AgentSessionWorktreeRuntime.isReadyForInitialWorktreeCommit(session)
    }

    private func discardFreshFirstSendDestinationIfPossible(
        _ tabID: UUID, claim: AgentComposerSubmitClaim
    ) async {
        let sourceTabID = claim.attempt.sourceTabID
        guard claim.scope === runtimeSessionStore, tabID != sourceTabID, let session = sessions[tabID],
              claim.cancellation.destination == nil || claim.cancellation.destination === session
        else { return }
        func ownsDiscard() -> Bool {
            claim.scope === runtimeSessionStore && sessions[tabID] === session && isFreshFirstSendDestination(session)
                && session.draftText.isEmpty && workspaceManager?.composeTab(with: tabID)?.isPinned != true
        }
        guard ownsDiscard() else { return }
        let wasPresented = currentTabID == tabID
        if promptManager?.currentComposeTabs.contains(where: { $0.id == tabID }) == true {
            await promptManager?.closeComposeTab(tabID, deletionOrigin: .automaticDiscard, isMutationContextCurrent: ownsDiscard)
        } else {
            removeRuntimeSession(tabID: tabID)
            sessionIndexStore.removeSortDate(forTabID: tabID)
            removePendingUIRefresh(for: tabID)
        }
        if wasPresented, claim.scope === runtimeSessionStore, sessions[sourceTabID] === claim.sourceSession {
            await promptManager?.switchComposeTab(sourceTabID, focusIntent: .preservesLiveText)
        }
    }

    @discardableResult
    func submitUserTurn(
        text: String,
        tabID: UUID,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        autoEffortAudit: AgentAutomationTurnAudit.Feature? = nil,
        routerAudit: AgentAutomationTurnAudit.Feature? = nil,
        autoWorkflow: AutoWorkflowTurnSelection? = nil,
        repromptedText: String? = nil,
        repromptAudit: AgentAutomationTurnAudit.Reprompt? = nil,
        isLocalComposerInput: Bool = true,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        scheduledProviderSwitchSubmission: ((Task<UserTurnSubmissionResult, Never>) -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        let originatingHost = providerSwitchClaim?.canonicalHost
        let session: TabSession
        let availability: AgentModelCatalog.AvailabilityContext
        if let claim = providerSwitchClaim, let originatingHost {
            guard let target = claim.cancellation.runTarget, target.tabID == tabID, claim.ownsInput(to: target),
                  let originatingAvailability = originatingHost.workspaceActivation?.modelAvailability
            else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
            session = target
            availability = originatingAvailability
        } else {
            session = self.session(for: tabID)
            availability = agentAvailabilityContext
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard repromptedText == nil || isLocalComposerInput else { return .blocked(message: "Re-prompt is local composer input only.") }
        let draftOrigin = providerSwitchClaim?.attempt.draftOrigin ?? .session
        let usesSessionAttachments = isLocalComposerInput && codexAttemptID == nil && remoteAttachments == nil && draftOrigin.usesSessionAttachments
        let attachmentsToSend = usesSessionAttachments ? session.pendingFileAttachments : (remoteAttachments ?? [])
        let taggedFilesToSend = usesSessionAttachments ? session.pendingTaggedFileAttachments : []
        if AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) {
            return .blocked(message: AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message)
        }
        guard !trimmedText.isEmpty || !attachmentsToSend.isEmpty || !taggedFilesToSend.isEmpty else {
            return .blocked(message: "")
        }
        let nativeSlashCommand = resolvedNativeSlashCommand(in: trimmedText, session: session)
        if remoteInterviewFirst == true, nativeSlashCommand?.command.behavior == .controlPlane {
            return .blocked(message: "Interview first requires a message that starts an agent turn.")
        }
        if let nativeSlashCommand,
           nativeSlashCommand.command == .computerUse,
           CodexComputerUseWorkflow.isOffCommand(argumentsText: nativeSlashCommand.argumentsText)
        {
            guard isLocalComposerInput, codexAttemptID == nil else {
                return .blocked(message: "Computer Use accepts only local-user input.")
            }
            guard attachmentsToSend.isEmpty, taggedFilesToSend.isEmpty else {
                return .blocked(message: "/computer-use off does not accept attachments or tagged files.")
            }
            session.codexController?.revokeComputerUseAutoApproval()
            // Off is local control: no hydration, provider input, or companion availability
            // is required. Fence immediately, including while native startup is suspended.
            let releaseAdmission = session.holdCodexComputerUseAdmission()
            Task { @MainActor [weak self] in
                defer { releaseAdmission() }
                guard let self else { return }
                await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
                guard sessions[tabID] === session,
                      session.operationAdmissionFailureMessage == nil else { return }
                session.appendItem(AgentChatItem.system("Computer Use is off for this chat.", sequenceIndex: session.nextSequenceIndex))
                requestUIRefresh(tabID: tabID, urgent: true)
                persistenceRuntime.scheduleSave(for: tabID)
            }
            return .submitted
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: availability) else {
            return .blocked(message: unavailableAgentMessage(for: session.selectedAgent))
        }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
           !retireTimedOutManagedStopIfEligible(session)
        {
            return .blocked(message: "Stopping this run…")
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return .blocked(message: CodexManagedSessionFence.blockedMessage)
        }

        if originatingHost == nil || originatingHost === runtimeHost {
            scheduleSkillCatalogRefresh()
        }

        let restorationSelectedWorkflow = session.selectedWorkflow
        let activeWorkflow = effectiveWorkflow(session: session, autoWorkflow: autoWorkflow)
        let restorationSelectedWorkflowMutationGeneration = session.userWorkflowSelectionMutationGeneration
        let nativePreparedTurn: NativeSlashPreparedUserTurn?
        if let nativeSlashCommand {
            if let validationFailure = validateNativeSlashCommandUsage(
                nativeSlashCommand,
                session: session,
                attachments: attachmentsToSend,
                taggedFiles: taggedFilesToSend,
                activeWorkflow: activeWorkflow
            ) {
                return validationFailure
            }
            switch nativeSlashCommand.command.behavior {
            case .controlPlane:
                let goalAction: CodexAgentModeCoordinator.GoalSlashAction? = nativeSlashCommand.command == .goal
                    ? CodexAgentModeCoordinator.goalSlashAction(from: nativeSlashCommand.argumentsText)
                    : nil
                let progressRestoreState = beginNativeSlashControlProgressIfNeeded(
                    command: nativeSlashCommand.command,
                    action: goalAction,
                    session: session
                )
                linkExecutionRuntime.agentSelfCompactCancelForAcceptedLocalInput(session)
                appendOptimisticGoalObjectiveUserBubbleIfNeeded(
                    action: goalAction,
                    session: session,
                    workflow: activeWorkflow,
                    composerOrigin: isLocalComposerInput && codexAttemptID == nil ? composerOrigin : nil
                )
                Task { [weak self] in
                    guard let self else { return }
                    if let codexAttemptID {
                        guard await session.codexSteerAckTracker.awaitDispatchAuthorization(
                            attemptID: codexAttemptID
                        ) else { return }
                    }
                    let result = await submitNativeSlashCommandAfterHydration(
                        tabID: tabID,
                        invocation: nativeSlashCommand,
                        selectedWorkflowForGoal: activeWorkflow,
                        progressRestoreState: progressRestoreState
                    )
                    guard let codexAttemptID else { return }
                    let state: CodexSteerAckTracker.TerminalState = switch result {
                    case .succeeded:
                        .controlAccepted
                    case let .failed(message):
                        .failed(message: message)
                    case nil:
                        .stale(reason: "Native Codex slash command could not be delivered because the session changed before execution.")
                    }
                    session.codexSteerAckTracker.resolve(attemptID: codexAttemptID, state: state)
                }
                return .submitted
            case .userTurnWrapper:
                nativePreparedTurn = prepareNativeSlashPreparedUserTurn(nativeSlashCommand)
            }
        } else {
            nativePreparedTurn = nil
        }
        if nativePreparedTurn == nil,
           let validationFailure = validateSlashSkillUsage(in: trimmedText, activeWorkflow: activeWorkflow, agentKind: session.selectedAgent)
        {
            return validationFailure
        }

        // If no explicit workflow but a slash-skill is present, create a display-only
        // workflow for the chat bubble so the user sees which skill was used.
        // template is nil → wrapUserText is a no-op; actual expansion happens later
        // via expandSlashSkillInvocationIfNeeded in the augmentation path.
        let bubbleWorkflow: AgentWorkflowDefinition? = {
            if let nativePreparedTurn {
                return nativePreparedTurn.bubbleWorkflow
            }
            if activeWorkflow != nil {
                return activeWorkflow
            }
            let input = originatingHost?.scope.installedProviderInput ?? providerInputRuntime
            guard let invocation = input.resolvedSlashSkillInvocations(in: trimmedText, agentKind: session.selectedAgent).first else { return nil }
            return invocation.definition.asBubbleWorkflowDefinition()
        }()

        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: (originatingHost ?? runtimeHost).effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) { return .blocked(message: reason.message) }

        if AgentSessionAttachmentRuntime.refusesFiles(attachmentsToSend, for: session, links: originatingHost?.scope.linkExecution ?? linkExecutionRuntime) {
            return .blocked(message: AgentSessionAttachmentRuntime.activeSendRefusalMessage)
        }

        // An unloaded payload may restore a pending switch. Its composer remains untouched until
        // hydration and actual input admission finish.
        if originatingHost == nil, usesSessionAttachments, session.pendingHandoff.providerSwitchDelivery == nil,
           !(isLocalComposerInput && codexAttemptID == nil && !taggedFilesToSend.isEmpty),
           session.activeAgentSessionID == nil || session.hasLoadedPersistedState
        {
            session.selectedWorkflow = nil
            selectedWorkflow = nil
            session.pendingFileAttachments.removeAll()
            session.pendingTaggedFileAttachments.removeAll()
        }

        if session.activeAgentSessionID != nil, !session.hasLoadedPersistedState {
            Self.logCodexDebug("[AgentModeVM][RunID] deferring send until hydration completes for tab \(tabID)")
            guard let sessionID = session.activeAgentSessionID,
                  let originalWriter = try? runtimeWriter(sessionID: sessionID),
                  originalWriter.scope === runtimeSessionStore, originalWriter.session === session,
                  originalWriter.isCurrent, !originalWriter.scope.isRetiring
            else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
            linkExecutionRuntime.agentSelfCompactCancelForAcceptedLocalInput(session)
            let stopFence = AgentRunStartStopFence(session: session)
            // This operation-local task retains its original owner until hydration settles;
            // do not store it as a persistent session-owned task.
            let deferred = Task<UserTurnSubmissionResult, Never> { [weak self] in
                guard let self else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                return await submitUserTurnAfterHydration(
                    tabID: tabID,
                    originalWriter: originalWriter,
                    trimmedText: trimmedText,
                    attachmentsToSend: attachmentsToSend,
                    taggedFilesToSend: taggedFilesToSend,
                    activeWorkflow: bubbleWorkflow,
                    nativePreparedTurn: nativePreparedTurn,
                    codexAttemptID: codexAttemptID,
                    rawDraftText: rawDraftText,
                    composerOrigin: composerOrigin,
                    autoEffortSelection: autoEffortSelection,
                    autoEffortAudit: autoEffortAudit,
                    routerAudit: routerAudit,
                    repromptedText: repromptedText,
                    repromptAudit: repromptAudit,
                    restorationSelectedWorkflow: restorationSelectedWorkflow,
                    restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    stopFence: stopFence,
                    isLocalComposerInput: isLocalComposerInput,
                    remoteInterviewFirst: remoteInterviewFirst,
                    providerSwitchClaim: providerSwitchClaim
                )
            }
            scheduledProviderSwitchSubmission?(deferred)
            return .submitted
        }

        return submitPreparedUserTurn(
            tabID: tabID,
            session: session,
            trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend,
            taggedFilesToSend: taggedFilesToSend,
            activeWorkflow: bubbleWorkflow,
            nativePreparedTurn: nativePreparedTurn,
            codexAttemptID: codexAttemptID,
            rawDraftText: rawDraftText,
            composerOrigin: composerOrigin,
            autoEffortSelection: autoEffortSelection,
            autoEffortAudit: autoEffortAudit,
            routerAudit: routerAudit,
            repromptedText: repromptedText,
            repromptAudit: repromptAudit,
            restorationSelectedWorkflow: restorationSelectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            isLocalComposerInput: isLocalComposerInput,
            remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim,
            scheduledProviderSwitchSubmission: scheduledProviderSwitchSubmission
        )
    }

    #if DEBUG
        func test_replaceSessionForDeferredHydration(tabID: UUID, with replacement: TabSession) {
            precondition(replacement.tabID == tabID)
            installRuntimeSession(replacement)
        }
    #endif

    @discardableResult
    func submitUserTurnAfterHydration(
        tabID: UUID,
        originalWriter: AgentSessionRuntimeStore.Writer,
        trimmedText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        autoEffortAudit: AgentAutomationTurnAudit.Feature? = nil,
        routerAudit: AgentAutomationTurnAudit.Feature? = nil,
        repromptedText: String? = nil,
        repromptAudit: AgentAutomationTurnAudit.Reprompt? = nil,
        restorationSelectedWorkflow: AgentWorkflowDefinition? = nil,
        restorationSelectedWorkflowMutationGeneration: UInt64? = nil,
        stopFence: AgentRunStartStopFence,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil
    ) async -> UserTurnSubmissionResult {
        let session = originalWriter.session
        guard originalWriter.scope === runtimeSessionStore, sessions[tabID] === session,
              originalWriter.ownsPersistentClaim
        else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        func rejected(_ message: String) -> UserTurnSubmissionResult {
            if isLocalComposerInput, originalWriter.ownsPersistentClaim {
                let submittedDraft = rawDraftText ?? trimmedText
                restoreRejectedManualSubmissionComposerState(
                    repromptedText: repromptedText,
                    tabID: tabID, session: session,
                    draftText: draftRuntime.text(for: tabID) == submittedDraft ? "" : submittedDraft,
                    attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                    selectedWorkflow: restorationSelectedWorkflow,
                    selectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    message: message
                )
            }
            return .blocked(message: message)
        }
        guard originalWriter.isCurrent, !originalWriter.scope.isRetiring else {
            return rejected(Self.staleComposerSubmitTargetMessage)
        }
        guard !Task.isCancelled, stopFence.permitsStart(of: session) else {
            return rejected("This scheduled run was cancelled by Stop.")
        }
        if session.selectedAgent == .codexExec, CodexManagedSessionFence.shared.isFenced {
            return rejected(CodexManagedSessionFence.blockedMessage)
        }
        await prepareSessionForRunStart(tabID: tabID, session: session)
        guard originalWriter.isCurrent, sessions[tabID] === session else {
            return rejected(Self.staleComposerSubmitTargetMessage)
        }
        let hydratedSession = session
        guard !Task.isCancelled, stopFence.permitsStart(of: hydratedSession)
        else { return rejected("This scheduled run was cancelled by Stop.") }
        if let message = hydratedSession.operationAdmissionFailureMessage { return rejected(message) }
        guard case .success = originalWriter.admitCommand() else {
            return rejected(Self.staleComposerSubmitTargetMessage)
        }
        let carriedSwitch = hydratedSession.pendingHandoff.providerSwitchDelivery != nil
        var pending: Task<UserTurnSubmissionResult, Never>?
        let immediate = submitPreparedUserTurn(
            tabID: tabID,
            session: hydratedSession,
            trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend,
            taggedFilesToSend: taggedFilesToSend,
            activeWorkflow: activeWorkflow,
            nativePreparedTurn: nativePreparedTurn,
            codexAttemptID: codexAttemptID,
            rawDraftText: rawDraftText,
            composerOrigin: composerOrigin,
            autoEffortSelection: autoEffortSelection,
            autoEffortAudit: autoEffortAudit,
            routerAudit: routerAudit,
            repromptedText: repromptedText,
            repromptAudit: repromptAudit,
            restorationSelectedWorkflow: restorationSelectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            stopFence: stopFence,
            isLocalComposerInput: isLocalComposerInput,
            remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim,
            scheduledProviderSwitchSubmission: { pending = $0 }
        )
        let result: UserTurnSubmissionResult = if let pending {
            await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
        } else { immediate }
        if case let .blocked(message) = result { return rejected(message) }
        guard result == .submitted else { return result }
        guard originalWriter.ownsPersistentClaim else { return result }
        if !carriedSwitch {
            // Consume only the submitted snapshot, never B/W2 added while A/W1 was hydrating.
            if isLocalComposerInput, hydratedSession.userWorkflowSelectionMutationGeneration == restorationSelectedWorkflowMutationGeneration,
               hydratedSession.selectedWorkflow == restorationSelectedWorkflow
            {
                hydratedSession.selectedWorkflow = nil
                if currentTabID == tabID { selectedWorkflow = nil }
            }
            let imageIDs = Set(attachmentsToSend.map(\.id))
            let fileIDs = Set(taggedFilesToSend.map(\.id))
            hydratedSession.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
            hydratedSession.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
        }
        return result
    }

    static func validatedSteeringOriginRunID(
        capturedRunID: UUID?,
        currentRunID: UUID?
    ) -> UUID? {
        guard let capturedRunID, capturedRunID == currentRunID else { return nil }
        return capturedRunID
    }

    static func shouldWakeParentAgentRunWaitersForActiveSubmit(
        selectedAgent: AgentProviderKind,
        codexCompactionInFlight: Bool
    ) -> Bool {
        selectedAgent != .codexExec || codexCompactionInFlight
    }

    #if DEBUG
        static func test_validatedSteeringOriginRunID(
            capturedRunID: UUID?,
            currentRunID: UUID?
        ) -> UUID? {
            validatedSteeringOriginRunID(
                capturedRunID: capturedRunID,
                currentRunID: currentRunID
            )
        }

        static func test_shouldWakeParentAgentRunWaitersForActiveSubmit(
            selectedAgent: AgentProviderKind,
            codexCompactionInFlight: Bool
        ) -> Bool {
            shouldWakeParentAgentRunWaitersForActiveSubmit(
                selectedAgent: selectedAgent,
                codexCompactionInFlight: codexCompactionInFlight
            )
        }
    #endif

    func removeUnconfirmedOptimisticCodexUserItem(
        session: TabSession,
        itemID: UUID,
        reason: String,
        scope: AgentSessionRuntimeStore.Scope
    ) {
        guard let membership = scope.membership(of: session),
              let index = session.items.firstIndex(where: { $0.id == itemID }),
              session.removeItem(at: index) != nil
        else { return }
        Self.steeringDebugLog(
            "[AgentRunSteeringWake] removed unconfirmed Codex optimistic item tab=\(session.tabID) itemID=\(itemID) reason=\(reason)"
        )
        guard membership.isCurrent else { return }
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        if membership.isCurrent { scope.persistence.scheduleSave(for: session) }
    }
}
