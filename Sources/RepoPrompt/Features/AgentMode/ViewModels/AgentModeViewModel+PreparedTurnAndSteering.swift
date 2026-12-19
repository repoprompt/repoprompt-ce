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
    // MARK: - Managed cross-session steer

    var runtimeInputEnvironmentSource: @MainActor () -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        let hadWorkspaceOwner = workspaceManager != nil
        return { [weak manager = workspaceManager, settings = modelRouterSettingsStore, tools = runtimeHost.route.toolExecutionRuntime] in
            let workspaceID = manager?.activeWorkspaceID
            return .init(
                workspaceID: workspaceID,
                resourcesAreCurrent: { [weak manager] in
                    if let manager { return manager.activeWorkspaceID == workspaceID }
                    return !hadWorkspaceOwner && workspaceID == nil
                }, settings: settings, tools: tools
            )
        }
    }

    func managedInputEnvironment() -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        runtimeInputEnvironmentSource()
    }

    /// The provider route a managed cross-session steer would take right now, following
    /// `submitPreparedUserTurn`'s own branch order, or `nil` when no managed route exists.
    ///
    /// It lives beside submission because classification happens before the attributed row exists.
    /// An idle target uses the durable send transaction. ACP's serialized queue carries managed
    /// context through flush and follow-up, and only local draft text can return to the composer.
    func agentSessionLinkManagedSteerRoute(for session: TabSession) -> AgentSessionLinkManagedSteerRoute? {
        linkExecutionRuntime.agentSessionLinkManagedSteerRoute(for: session)
    }

    /// Withdraws a managed turn whose live state no longer matches the route it was classified onto.
    ///
    /// Classification and submission share one main-actor pass, so this is a drift guard rather than
    /// an expected path. It never starts a run, never queues a follow-up, and never restores a
    /// composer draft: it removes the attributed row it just appended and reports `notAccepted`.
    private func withdrawAgentSessionLinkManagedTurn(
        _ managedTurn: AgentNoncomposerTurn,
        userItemID: UUID,
        session: TabSession,
        tabID: UUID,
        anchorRollback: AgentTurnUserAnchorRollbackState
    ) {
        if let index = session.items.firstIndex(where: { $0.id == userItemID }) {
            _ = session.removeItem(at: index)
        }
        rollbackAgentTurnUserAnchor(anchorRollback, session: session)
        updateBindingsFromSession(session)
        requestUIRefresh(tabID: tabID, urgent: true)
        persistenceRuntime.scheduleSave(for: session)
        managedTurn.sink.resolve(.notAccepted(
            message: "The session changed state before the steer could be routed. Nothing was delivered."
        ))
    }

    /// Appends one attributed managed-steer row and hands its framed text to the provider route,
    /// synchronously, exactly as a local composer submission would — minus every piece of composer
    /// state. The caller has already won the authority fence and classified `route` in this same
    /// main-actor pass; the provider-level outcome arrives on `turn.sink`.
    ///
    /// - Returns: `false` when the submission path refused before appending anything.
    @discardableResult
    func submitAgentSessionLinkManagedSteer(
        tabID: UUID,
        session: TabSession,
        displayText: String,
        turn: AgentSessionLinkManagedTurn,
        route: AgentSessionLinkManagedSteerRoute
    ) -> Bool {
        submitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText,
            turn: AgentNoncomposerTurn(managed: turn), route: route
        )
    }

    /// App-authored scope decisions use ordinary noncomposer submission, never the user's draft,
    /// attachments, workflow, or interview preference. Busy sessions retain the notice at its owner.
    func submitDelegationDecision(
        _ batch: AgentDelegationDecisionBatch, tabID: UUID, expectedSessionID: UUID, stopFence: AgentRunStartStopFence,
        resuming persisted: AgentSessionLinkSendDelivery? = nil
    ) async -> DelegationDecisionDeliveryOutcome {
        let text = batch.text
        let deletion = AgentSessionDeletionRegistry.shared
        guard !WindowStatesManager.shared.isTerminating,
              !deletion.isPermanentlyDeleted(sessionID: expectedSessionID),
              !deletion.isDeletionInProgress(sessionID: expectedSessionID) else { return .retry }
        guard let session = sessions[tabID], session.activeAgentSessionID == expectedSessionID,
              stopFence.permitsQueuedDelivery(to: session),
              let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) else { return .retry }
        var readiness = AgentSessionLinkDeliveryReadiness.snapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )
        if session.runState == .waitingForUser, session.instructionContinuation != nil {
            readiness.runStateIsActive = false
            readiness.hasWaitingPrompt = false
        }
        guard AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness).isReady else { return .retry }
        if persisted != nil, session.runState.isActive {
            return .retry
        }
        if let persisted, !session.items.contains(where: { $0.id == persisted.targetItemID && $0.kind == .user && $0.text == text }) {
            return .indeterminate // Never recreate an accepted row whose identity can no longer be proved.
        }
        // An app-authored decision resumes an idle requester; it is not an active managed steer.
        // The steer path deliberately withdraws idle input, so use the existing claimed, durable
        // noncomposer start instead. No draft, workflow, provider permission or link is borrowed.
        if !session.runState.isActive {
            guard let target = makeComposerSubmitTarget(tabID: tabID, session: session),
                  target.route == .existingAgentSession, target.expectedSourceAgentSessionID == expectedSessionID
            else { return .retry }
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
            )
            guard case let .claimed(claim) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else { return .retry }
            let isCurrent: @MainActor () -> Bool = {
                !WindowStatesManager.shared.isTerminating
                    && WindowStatesManager.shared.allWindows.contains { $0.windowID == self.windowID && !$0.isClosing && $0.agentModeViewModel === self }
                    && self.runtimeHost.routeID == endpoint.windowID && !self.runtimeHost.route.isClosing
                    && self.sessions[tabID] === session && stopFence.permitsStart(of: session)
                    && self.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) == endpoint
                    && self.composerSubmitRuntime.isCurrent(claim)
                    && !deletion.isPermanentlyDeleted(sessionID: expectedSessionID)
                    && !deletion.isDeletionInProgress(sessionID: expectedSessionID)
                    && AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkDeliveryReadiness.snapshot(
                        session: session, endpointMatchesGrant: true, isClosing: false, ignoresComposerSubmissionInFlight: true,
                        ignoresProviderSwitchStalenessAfterAcceptance: true
                    )) == nil
            }
            let outcome: AgentSessionLinkSendTransactionOutcome = if let persisted {
                await linkExecutionRuntime.startPersistedNoncomposerTurn(
                    session: session, tabID: tabID, claim: claim, savedItemID: persisted.targetItemID,
                    acceptedAt: persisted.acceptedAt, providerMessage: text, stopFence: stopFence,
                    dispatchIsCurrent: isCurrent
                )
            } else {
                await linkExecutionRuntime.persistAndStartNoncomposerTurn(
                    session: session, tabID: tabID, workspaceID: endpoint.workspaceID,
                    claim: claim, displayText: text, providerMessage: text, workflow: nil,
                    attribution: nil, delegationDecisionBatch: batch, stopFence: stopFence, dispatchIsCurrent: isCurrent
                )
            }
            let result = Self.delegationDecisionOutcome(outcome)
            if case .indeterminate = result {
                session.appendItem(.error("The approval notice's save is unconfirmed. It may already be on disk; it will not be duplicated or claimed delivered. Check this session before retrying.", sequenceIndex: session.nextSequenceIndex))
            }
            return result
        }
        let submission = submitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: text,
            attachmentsToSend: [], taggedFilesToSend: [], activeWorkflow: nil,
            managedTurn: AgentNoncomposerTurn(
                endpoint: endpoint, providerText: text, sink: AgentSessionLinkManagedSteerSink()
            ),
            delegationDecisionBatch: batch,
            stopFence: AgentRunStartStopFence(session: session), isLocalComposerInput: false
        )
        if case .submitted = submission {
            return .submitted
        }
        return .retry
    }

    static func delegationDecisionOutcome(_ outcome: AgentSessionLinkSendTransactionOutcome) -> DelegationDecisionDeliveryOutcome {
        switch outcome {
        case .blocked(.persistenceIndeterminate): .indeterminate
        case .blocked: .retry
        case let .delivered(delivery) where delivery.deliveryState == .persisted || delivery.deliveryState == .runStartFailed: .persisted(delivery)
        case .delivered: .submitted
        }
    }

    /// Shares prepared submission and provider settlement without borrowing link authority.
    @discardableResult
    func submitNoncomposerSteer(
        tabID: UUID,
        session: TabSession,
        displayText: String,
        turn: AgentNoncomposerTurn,
        route: AgentSessionLinkManagedSteerRoute,
        workflow: AgentWorkflowDefinition? = nil,
        originatingCommand: AgentSessionRuntimeStore.Command? = nil,
        routeIsCurrent: AgentDispatchCondition? = nil
    ) -> Bool {
        linkExecutionRuntime.submitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText,
            turn: turn, route: route, workflow: workflow,
            environment: routeIsCurrent.map { managedInputEnvironment().requiring($0) } ?? managedInputEnvironment(),
            originatingCommand: originatingCommand
        )
    }

    static func agentSessionLinkManagedSteerOutcome(
        for state: CodexSteerAckTracker.TerminalState
    ) -> AgentSessionLinkManagedSteerOutcome {
        AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcome(for: state)
    }

    /// Non-mutating ordinary text composition, shared by submission and destination preview.
    func composeOrdinaryUserTurnText(
        _ text: String,
        computerUseArmed: Bool,
        includesInterview: Bool,
        workflow: AgentWorkflowDefinition?,
        includeBuiltInCleanupGuidance: Bool
    ) -> String {
        var effectiveUserText = text
        if computerUseArmed {
            effectiveUserText = CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: effectiveUserText)
        }
        if includesInterview {
            effectiveUserText = """
            <interview_first>
            Before starting this task, interview me to make sure you fully understand what I need. Follow these rules exactly:
            \("")
            1. Ask ONE question at a time using the `ask_user` tool. Always include an `options` array with 2–4 concrete multiple-choice answers so I can respond quickly. Add a final option like "Other (I'll explain)" when my answer might not be listed.
            2. After each answer, adapt your next question based on what I told you. Narrow in on specifics — don't repeat what you already know.
            3. Ask 1–3 questions total. Stop early if the task is already clear enough.
            4. After the interview, briefly summarize what you learned and how it shapes your approach, then proceed with the task.
            \("")
            Example flow:
            - Q1: "What's the main goal?" → options: ["Add new feature", "Fix a bug", "Refactor existing code", "Other (I'll explain)"]
            - User picks "Add new feature"
            - Q2 (adapted): "Where should this feature live?" → options: ["Extend FooView", "New standalone view", "Backend service layer", "Other (I'll explain)"]
            - ...and so on, each question building on previous answers.
            </interview_first>
            \("")
            \(effectiveUserText)
            """
        }

        return workflow?.wrapUserText(
            effectiveUserText,
            housekeeping: runtimeHost.effectiveWorkflowRouteToolSupport.workflowHousekeeping(enabled: includeBuiltInCleanupGuidance)
        ) ?? effectiveUserText
    }

    @discardableResult
    func submitPreparedUserTurn(
        tabID: UUID,
        session: TabSession,
        trimmedText originalText: String,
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
        managedTurn: AgentNoncomposerTurn? = nil,
        delegationDecisionBatch: AgentDelegationDecisionBatch? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation? = nil,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil,
        preparedTaggedInput: String? = nil,
        consumesComposerState: Bool = true,
        scheduledProviderSwitchSubmission: ((Task<UserTurnSubmissionResult, Never>) -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: (providerSwitchClaim?.canonicalHost ?? runtimeHost).effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) { return .blocked(message: reason.message) }
        guard repromptedText == nil || (isLocalComposerInput && managedTurn == nil) else { return .blocked(message: "Re-prompt is local composer input only.") }
        let trimmedText = repromptedText ?? originalText
        let canonicalHost = providerSwitchClaim?.canonicalHost
        let canonicalLocalDispatch = (canonicalHost != nil || runtimeHost.workspaceActivation != nil)
            && isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
        if canonicalLocalDispatch {
            guard let claim = providerSwitchClaim, canonicalHost != nil,
                  claim.scope.submissions.dispatchCommand(for: claim, on: session) != nil
            else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard stopFence?.permitsStart(of: session) ?? true else {
            return .blocked(message: "This scheduled run was cancelled by Stop.")
        }
        if nativePreparedTurn?.shouldEnableCodexComputerUse == true, !session.isCodexComputerUseArmed {
            return .blocked(message: "Enable Computer Use in this tab before submitting /computer-use.")
        }
        if nativePreparedTurn?.shouldEnableCodexComputerUse == true {
            guard isLocalComposerInput, managedTurn == nil, codexAttemptID == nil else {
                return .blocked(message: "Enable Computer Use in this tab before submitting /computer-use.")
            }
        }
        Self.logCodexDebug("[AgentModeVM] submitUserTurn: tabID=\(tabID), selectedAgent=\(session.selectedAgent), attachments=\(attachmentsToSend.count), taggedFiles=\(taggedFilesToSend.count), workflow=\(activeWorkflow?.displayName ?? "none")")
        // Composer claims preserve the exact raw snapshot separately from provider-normalized text.
        // A managed cross-session steer has no composer draft and must never restore one: an empty
        // restoration draft keeps every rollback path from writing the overseer's words into the
        // target user's composer.
        let restorationDraftText = managedTurn == nil ? (rawDraftText ?? originalText) : ""

        let bubbleText: String
        if !trimmedText.isEmpty {
            // When a slash-skill is active, strip the `/skillname` prefix from the bubble
            // so the user sees only their arguments (the skill pill shows the command name).
            if repromptedText == nil, let workflow = activeWorkflow, workflow.displayName.hasPrefix("/") {
                let tokens = AgentSessionProviderInputRuntime.extractSlashSkillTokens(from: trimmedText)
                if let token = tokens.first {
                    let argsText = (trimmedText as NSString)
                        .substring(with: token.argumentsRange)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    bubbleText = argsText.isEmpty ? trimmedText : argsText
                } else {
                    bubbleText = trimmedText
                }
            } else {
                bubbleText = trimmedText
            }
        } else if !attachmentsToSend.isEmpty {
            bubbleText = "Sent \(attachmentsToSend.count) attachment\(attachmentsToSend.count == 1 ? "" : "s")"
        } else {
            bubbleText = "Included \(taggedFilesToSend.count) file\(taggedFilesToSend.count == 1 ? "" : "s")"
        }
        // Prepend interview instruction to the user message if enabled (first message only).
        // A managed steer carries its own RepoPrompt-framed provider text and never consumes the
        // target user's interview preference.
        let computerUseArmedAtComposition = session.isCodexComputerUseArmed
        let unexpandedWrappedText = composeOrdinaryUserTurnText(
            managedTurn?.providerText ?? nativePreparedTurn?.providerText ?? trimmedText,
            computerUseArmed: nativePreparedTurn == nil && computerUseArmedAtComposition,
            includesInterview: managedTurn == nil && (remoteInterviewFirst ?? interviewFirst)
                && (session.items.isEmpty || !session.items.contains(where: { $0.kind == .assistant })),
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
        )
        let wrappedText = providerSwitchPreparation?.rawInput ?? preparedTaggedInput ?? unexpandedWrappedText
        // Once the .sending dispatch is owned by a live run (ACP keeps the marker until the turn's
        // physical acceptance), ordinary input is steering or continuation on that same run, not a
        // new handover decision. Routing it through switch admission would refuse it — including the
        // turn's own waiting-continuation reply, which would deadlock the turn.
        // Steers would cancel the ACP prompt carrying the handover (cancel + re-send), so only a
        // waiting-continuation reply may pass through while the bound dispatch is in flight;
        // everything else keeps the busy refusal until physical acceptance clears the marker.
        let switchInFlightOnActiveRun = session.pendingHandoff.providerSwitchDelivery == .sending
            && session.runState == .waitingForUser && session.instructionContinuation != nil
            && AgentSessionLinkDeliveryReadiness.providerSwitchHasOwnedCarryingAttempt(session)
            && session.pendingHandoff.providerSwitchDispatch?.dispatchID != nil
        let requiresAttachmentAdmission = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
            && !taggedFilesToSend.isEmpty && preparedTaggedInput == nil
        if (session.pendingHandoff.providerSwitchDelivery != nil && providerSwitchPreparation == nil && !switchInFlightOnActiveRun)
            || requiresAttachmentAdmission
        {
            let claim: AgentComposerSubmitClaim
            let ownsClaim = providerSwitchClaim == nil
            if let providerSwitchClaim {
                guard providerSwitchClaim.ownsInput(to: session) else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                claim = providerSwitchClaim
            } else {
                guard let target = makeComposerSubmitTarget(tabID: tabID, session: session) else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rawDraftText ?? trimmedText)
                guard case let .claimed(acquired) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                claim = acquired
            }
            let capturedHandoff = session.pendingHandoff
            let capturedBinding = session.currentRestorationBindingToken
            let capturedWorkspaceID = workspaceManager?.activeWorkspaceID
            let canonicalCommand: AgentSessionRuntimeStore.Command?
            let originatingInput: AgentSessionProviderInputRuntime
            let originatingLinks: AgentSessionLinkExecutionRuntime
            if let canonicalHost {
                guard let command = canonicalHost.scope.submissions.dispatchCommand(for: claim, on: session),
                      let input = canonicalHost.scope.installedProviderInput, let links = canonicalHost.scope.linkExecution
                else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                canonicalCommand = command
                originatingInput = input
                originatingLinks = links
            } else {
                canonicalCommand = nil
                originatingInput = providerInputRuntime
                originatingLinks = linkExecutionRuntime
            }
            let capturedAgent = session.selectedAgent
            let capturedModel = session.selectedModelRaw
            let capturedStop = stopFence ?? claim.cancellation.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            let task = Task<UserTurnSubmissionResult, Never> { @MainActor [self] in
                defer { if ownsClaim { releaseComposerSubmitClaim(claim) } }
                #if DEBUG
                    await test_beforeProviderSwitchScheduledAdmission?(session)
                #endif
                guard session.isCodexComputerUseArmed == computerUseArmedAtComposition else {
                    return .blocked(message: Self.staleComposerSubmitTargetMessage)
                }
                @MainActor func inputIsCurrent() -> Bool {
                    let workspaceIsCurrent = if let canonicalHost {
                        canonicalCommand?.isCurrent == true && canonicalHost.workspaceActivation?.isCurrent == true
                    } else {
                        workspaceManager?.activeWorkspaceID == capturedWorkspaceID
                    }
                    return claim.ownsInput(to: session) && capturedStop.permitsStart(of: session)
                        && workspaceIsCurrent && !Task.isCancelled
                        && session.currentRestorationBindingToken == capturedBinding
                        && session.pendingHandoff == capturedHandoff
                        && session.selectedAgent == capturedAgent && session.selectedModelRaw == capturedModel
                        && session.isCodexComputerUseArmed == computerUseArmedAtComposition
                }
                guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                var preparedInput = preparedTaggedInput
                if requiresAttachmentAdmission {
                    let result: AgentSessionProviderInputRuntime.TaggedFileAugmentation
                    do {
                        result = try await originatingInput.prepareUserInput(
                            wrappedText, taggedFileAttachments: taggedFilesToSend, agent: capturedAgent,
                            workspacePaths: canonicalHost == nil ? currentWorkspacePaths() : [],
                            workspace: {
                                if let canonicalHost {
                                    return try await canonicalHost.captureCanonicalInput(session: session, command: canonicalCommand).workspace
                                }
                                return self.providerWorkspaceSource(tabID: tabID, session: session)
                            },
                            workspaceCaptureOrder: canonicalHost == nil ? .afterSkillExpansion : .beforeSkillExpansion,
                            skipsSlashExpansion: repromptedText != nil, isCurrent: inputIsCurrent
                        )
                    } catch {
                        return .blocked(message: "The originating workspace changed while reading the attachments.")
                    }
                    guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    if let failure = result.failureMessage {
                        let message = failure + "\nRemove the attachment(s) or retry before sending."
                        if ownsClaim, scheduledProviderSwitchSubmission == nil {
                            let submittedDraft = claim.attempt.rawDraftSnapshot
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
                    preparedInput = result.text
                    #if DEBUG
                        await test_afterExplicitTaggedFilePreparation?(session)
                    #endif
                    guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                }
                let admission: Result<AgentProviderSwitchSendPreparation?, AgentSessionLinkSendFailure> = if switchInFlightOnActiveRun || capturedHandoff.providerSwitchDelivery == nil {
                    .success(nil)
                } else {
                    await originatingLinks.providerSwitchSendAdmission(
                        session: session, input: preparedInput ?? wrappedText, attachments: attachmentsToSend,
                        taggedFiles: preparedInput == nil ? taggedFilesToSend : [],
                        skipsSlashExpansion: preparedInput != nil || repromptedText != nil,
                        isCurrent: inputIsCurrent
                    )
                }
                switch admission {
                case let .failure(failure):
                    let message = failure == .providerHandoverDoesNotFit && isLocalComposerInput
                        ? "Too long to send with the handover." : failure.message
                    // A managed steer has no caller awaiting this task; resolve its sink now or
                    // the overseer would wait out the outcome timeout for a turn never sent.
                    managedTurn?.sink.resolve(.notAccepted(message: message))
                    return .blocked(message: message)
                case let .success(preparation):
                    guard inputIsCurrent() else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    guard capturedHandoff.providerSwitchDelivery == nil || switchInFlightOnActiveRun || preparation != nil
                    else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    let result = submitPreparedUserTurn(
                        tabID: tabID, session: session, trimmedText: originalText,
                        attachmentsToSend: attachmentsToSend, taggedFilesToSend: taggedFilesToSend,
                        activeWorkflow: activeWorkflow, nativePreparedTurn: nativePreparedTurn,
                        codexAttemptID: codexAttemptID, rawDraftText: rawDraftText, composerOrigin: composerOrigin,
                        autoEffortSelection: autoEffortSelection, autoEffortAudit: autoEffortAudit, routerAudit: routerAudit,
                        repromptedText: repromptedText, repromptAudit: repromptAudit,
                        restorationSelectedWorkflow: restorationSelectedWorkflow,
                        restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                        managedTurn: managedTurn, stopFence: capturedStop, isLocalComposerInput: isLocalComposerInput,
                        remoteInterviewFirst: remoteInterviewFirst,
                        providerSwitchPreparation: preparation, providerSwitchClaim: claim,
                        preparedTaggedInput: preparedInput, consumesComposerState: consumesComposerState
                    )
                    if result == .submitted, ownsClaim, isLocalComposerInput { clearComposerDraftIfUnchanged(for: claim) }
                    return result
                }
            }
            scheduledProviderSwitchSubmission?(task)
            return .submitted // Existing sync ingress means scheduled; claimed/MCP callers await it.
        }
        if AgentSessionAttachmentRuntime.refusesFiles(attachmentsToSend, for: session, links: canonicalHost?.scope.linkExecution ?? linkExecutionRuntime) {
            return .blocked(message: AgentSessionAttachmentRuntime.activeSendRefusalMessage)
        }
        if !canonicalLocalDispatch, !taggedFilesToSend.isEmpty,
           (canonicalHost?.scope.linkExecution ?? linkExecutionRuntime).inputRouting(for: session, hasImages: !attachmentsToSend.isEmpty).composer == .followUp
        {
            return .blocked(message: AgentSessionAttachmentRuntime.activeSendRefusalMessage)
        }
        // Original attachments remain on the row and in every recovery snapshot. Only the
        // provider-facing list is consumed: prepared bytes must not be read a second time.
        let providerTaggedFiles = preparedTaggedInput == nil ? taggedFilesToSend : []
        let providerSkipsSlashExpansion = preparedTaggedInput != nil || repromptedText != nil
        if !canonicalLocalDispatch, let providerSwitchPreparation {
            guard linkExecutionRuntime.providerSwitchPreparationIsCurrent(providerSwitchPreparation, session: session)
            else {
                return .blocked(message: AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
            }
        }
        if consumesComposerState, !canonicalLocalDispatch, providerSwitchPreparation != nil || preparedTaggedInput != nil {
            if isLocalComposerInput {
                if session.userWorkflowSelectionMutationGeneration == restorationSelectedWorkflowMutationGeneration {
                    session.selectedWorkflow = nil
                    if currentTabID == tabID { selectedWorkflow = nil }
                }
                let imageIDs = Set(attachmentsToSend.map(\.id))
                let fileIDs = Set(taggedFilesToSend.map(\.id))
                session.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
                session.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
            }
        }
        if managedTurn == nil, remoteInterviewFirst == nil, interviewFirst, nativePreparedTurn == nil,
           isLocalComposerInput || providerSwitchPreparation != nil,
           session.items.isEmpty || !session.items.contains(where: { $0.kind == .assistant }) { interviewFirst = false }
        let codexCompactionInFlight = session.selectedAgent == .codexExec
            && codexCoordinator.isCodexCompactionInFlight(session: session)

        // Mentions in an overseer's words must not change the target user's file selection.
        if managedTurn == nil, canonicalHost == nil || canonicalHost === runtimeHost {
            autoSelectTaggedFilesForTurn(
                tabID: tabID,
                text: originalText,
                taggedFileAttachments: taggedFilesToSend
            )
        }

        var userItem = AgentChatItem.user(
            bubbleText,
            attachments: attachmentsToSend,
            taggedFileAttachments: taggedFilesToSend,
            sequenceIndex: session.nextSequenceIndex,
            workflow: activeWorkflow,
            crossSessionAttribution: managedTurn?.attribution,
            externalInputMetadata: managedTurn?.externalInputMetadata,
            dispatchedProviderText: managedTurn != nil || repromptedText != nil ? unexpandedWrappedText : nil
        )
        userItem.delegationDecisionBatch = delegationDecisionBatch
        let registersLocalComposerOrigin = composerOrigin == .localComposer && isLocalComposerInput
            && managedTurn == nil && codexAttemptID == nil && !trimmedText.isEmpty
        let steeringMessage: String? = if let managedTurn, managedTurn.externalInputMetadata != nil {
            managedTurn.providerText
        } else {
            trimmedText.isEmpty ? nil : (repromptedText == nil ? trimmedText : unexpandedWrappedText)
        }
        if canonicalLocalDispatch, let originalHost = canonicalHost, let claim = providerSwitchClaim {
            let afterRestartStop: (@MainActor () async -> Void)?
            let attachmentRestartFinished: (@MainActor () -> Void)?
            #if DEBUG
                afterRestartStop = test_afterClaudeAttachmentSelfCancel
                attachmentRestartFinished = test_claudeAttachmentRestartFinished
            #else
                afterRestartStop = nil
                attachmentRestartFinished = nil
            #endif
            let result = originalHost.scope.submissions.acceptCanonicalInput(
                .init(
                    row: userItem, message: wrappedText, providerTaggedFiles: providerTaggedFiles,
                    restorationDraftText: restorationDraftText,
                    followUpDraftText: preparedTaggedInput == nil && repromptedText == nil ? wrappedText : restorationDraftText,
                    steeringDraftText: repromptedText == nil ? trimmedText : restorationDraftText,
                    workflow: restorationSelectedWorkflow, workflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    autoEffortSelection: autoEffortSelection, routerAudit: routerAudit, autoEffortAudit: autoEffortAudit,
                    repromptAudit: repromptAudit, steeringMessage: steeringMessage, skipsSlashExpansion: providerSkipsSlashExpansion,
                    registersLocalComposerOrigin: registersLocalComposerOrigin,
                    consumesPreparedAttachments: consumesComposerState,
                    stopFence: stopFence, providerSwitchPreparation: providerSwitchPreparation
                ),
                claim: claim, host: originalHost,
                rejectedPresentation: { [weak self] message in
                    guard let self, runtimeHost === originalHost, sessions[tabID] === session else { return }
                    if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
                    if let repromptedText {
                        repromptUIStore.recoveries[tabID] = .init(
                            text: repromptedText, originalDraft: restorationDraftText, reason: message,
                            draftAtInvalidation: originalHost.scope.drafts.text(for: tabID)
                        )
                    }
                },
                afterAttachmentRestartStop: afterRestartStop, attachmentRestartFinished: attachmentRestartFinished
            )
            switch result {
            case .queued: return .submitted
            case let .refused(message): return .blocked(message: message)
            }
        }

        let originalScope = runtimeSessionStore
        let originalHost = runtimeHost
        let originalMembership = originalScope.membership(of: session)
        let originalBindingGeneration = session.bindingTransitionGeneration
        @MainActor func preparedTurnIsCurrent() -> Bool {
            originalMembership?.isCurrent == true
                && session.bindingTransitionGeneration == originalBindingGeneration
        }
        if session.runState.isActive, session.runState != .waitingForUser {
            streamRuntime.flushPendingAssistantDelta(session)
        }
        linkExecutionRuntime.agentSelfCompactCancelForAcceptedLocalInput(session)
        session.noteAcceptedTaskInput()
        userItem.sequenceIndex = session.nextSequenceIndex
        let acceptedSwitchPreparation = providerSwitchPreparation?.accepting(userItem.id, session: session)
        let turnRuntimeAnchorRollback = recordAgentTurnUserAnchor(for: session, userItem: userItem)
        session.appendItem(userItem)
        if isLocalComposerInput, managedTurn == nil, codexAttemptID == nil {
            session.composerStartCancellation?.recordOptimisticInput(userItem.id, on: session)
        }
        let localComposerCandidate: UUID? = if registersLocalComposerOrigin, let index = session.items.indices.last {
            session.registerLocalComposerCandidate(itemID: userItem.id, at: index)
        } else { nil }
        if managedTurn == nil, isLocalComposerInput,
           let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID)
        {
            session.observerWaitRelease = (
                session.runID, session.activeRunAttemptID,
                AgentSessionLinkRuntimeBridge.shared.acceptLocalInput(for: endpoint)
            )
        }
        managedTurn?.sink.noteAppended(itemID: userItem.id)
        let routerConfiguration = modelRouterSettingsStore.modelRouterConfiguration()
        let defaultRouterAudit = AgentAutomationTurnAudit.Feature(
            configured: routerConfiguration.enabled,
            eligible: false,
            judgmentRequested: false,
            decision: routerConfiguration.enabled ? .ineligible : .disabled
        )
        let autoEffortEnabled = modelRouterSettingsStore.autoEffortEnabled()
        let defaultAutoAudit = AgentAutomationTurnAudit.Feature(
            configured: autoEffortEnabled,
            eligible: false,
            judgmentRequested: false,
            decision: autoEffortEnabled ? .ineligible : .disabled
        )
        session.appendAutomationAudit(
            AgentAutomationTurnAudit(
                turnID: userItem.id,
                createdAt: userItem.timestamp,
                router: routerAudit ?? defaultRouterAudit,
                autoEffort: autoEffortAudit ?? defaultAutoAudit,
                acceptedProviderRaw: session.selectedAgent.rawValue,
                acceptedModelRaw: session.selectedModelRaw,
                acceptedEffortRaw: session.selectedReasoningEffortRaw,
                reprompt: repromptAudit
            )
        )
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        // This is the single acceptance point for every local user turn, including waiting-instruction
        // continuations, and deliberately so: it is where the local user takes the submission gate.
        // A wake that has not yet reached its own dispatch boundary loses here and is released with
        // no provider call and no row — its queued content simply rides this turn instead. A wake
        // that already owns the gate is left alone: its physical call may be in flight, so the user's
        // turn queues behind it as the next accepted successor rather than racing it.
        if let observerEndpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID) {
            linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: observerEndpoint, reason: .localUserWon)
        }
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: session)

        @MainActor func recoverRejectedPreparedTurn(draftText: String, message: String) {
            guard preparedTurnIsCurrent(), session.composerStartCancellation?.isWithdrawn != true,
                  restoreRejectedManualSubmissionComposerState(
                      repromptedText: repromptedText, tabID: tabID, session: session,
                      draftText: draftText, attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                      selectedWorkflow: restorationSelectedWorkflow,
                      selectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                      message: message, scope: originalScope
                  ),
                  preparedTurnIsCurrent()
            else { return }
            if let index = session.items.firstIndex(where: { $0.id == userItem.id }) {
                _ = session.removeItem(at: index)
            }
            guard preparedTurnIsCurrent() else { return }
            originalScope.turnTiming.rollbackAgentTurnUserAnchor(turnRuntimeAnchorRollback, session: session)
            originalScope.presentation.requestUIRefresh(for: session, urgent: true)
            if preparedTurnIsCurrent() { originalScope.persistence.scheduleSave(for: session) }
        }

        if session.runState == .running,
           !session.isMCPInstructionDispatchInProgress
        {
            Self.steeringDebugLog("[AgentRunSteeringWake] manual active submit accepted tab=\(tabID) runState=\(session.runState.rawValue) agent=\(session.selectedAgent.displayName) runID=\(String(describing: session.runID)) hasMCPContext=\(session.mcpControlContext != nil)")
            if let steeringOriginIdentity = activeRunSteeringOriginIdentity(for: session),
               Self.shouldWakeParentAgentRunWaitersForActiveSubmit(
                   selectedAgent: session.selectedAgent,
                   codexCompactionInFlight: codexCompactionInFlight
               )
            {
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session, let mcpServer else { return }
                    await mcpServer.wakeAgentRunWaitersOwnedByActiveRun(
                        runID: steeringOriginIdentity.runID,
                        source: "manual-active-submit-parent-run",
                        steeringMessage: steeringMessage,
                        steeringOriginRunID: { [weak self, weak session] in
                            guard let self, let session else { return nil }
                            return validatedSteeringOriginRunID(
                                steeringOriginIdentity,
                                session: session,
                                in: originalScope
                            )
                        },
                        publicationForSessionID: { [publication = originalScope.mcp] childSessionID in
                            publication.waitPublication(sessionID: childSessionID)
                        }
                    )
                }
            }
            if session.mcpControlContext != nil {
                wakeCurrentMCPWaitersForSteeringRequestFireAndForget(
                    for: session,
                    steeringMessage: steeringMessage,
                    source: "manual-active-submit-controlled-session",
                    scope: originalScope
                )
            }
        }

        if shouldSignalMCPInstructionDeliveredAfterOptimisticSubmit(for: session) {
            originalScope.mcp.signalMCPInstructionDeliveredFireAndForget(for: session)
        }

        @MainActor func dispatchWaitingInstruction() {
            let originalLinks = linkExecutionRuntime
            originalLinks.dispatchLocalWaitingInstruction(
                session: session, text: wrappedText, row: userItem, providerTaggedFiles: providerTaggedFiles ?? taggedFilesToSend,
                rollback: turnRuntimeAnchorRollback, draftText: restorationDraftText,
                workflow: restorationSelectedWorkflow, workflowGeneration: restorationSelectedWorkflowMutationGeneration, localComposerCandidate: localComposerCandidate,
                skipsSlashExpansion: providerSkipsSlashExpansion, managedTurn: managedTurn,
                rejectedPresentation: { [weak self] message in
                    guard let self, linkExecutionRuntime === originalLinks else { return }
                    if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
                    if let repromptedText {
                        repromptUIStore.recoveries[tabID] = .init(
                            text: repromptedText, originalDraft: restorationDraftText, reason: message,
                            draftAtInvalidation: draftRuntime.text(for: tabID)
                        )
                    }
                }
            )
        }

        let route = linkExecutionRuntime.inputRouting(for: session, hasImages: !attachmentsToSend.isEmpty).composer
        if route == .waitingInstruction, session.selectedAgent == .codexExec {
            dispatchWaitingInstruction()
            return .submitted
        }

        if route == .codex {
            let dispatchTicket = session.codexDispatchSerialGate.issueTicket()
            let producerStopFence = stopFence ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            @MainActor func removeOptimisticCodexRow(reason: String) {
                guard preparedTurnIsCurrent() else { return }
                removeUnconfirmedOptimisticCodexUserItem(
                    session: session, itemID: userItem.id, reason: reason, scope: originalScope
                )
            }
            let fallbackContext = TabSession.CodexFallbackSubmissionContext(
                queueID: UUID(),
                providerText: wrappedText,
                attachments: attachmentsToSend,
                taggedFileAttachments: taggedFilesToSend,
                draftText: restorationDraftText,
                optimisticUserItemID: userItem.id,
                origin: codexAttemptID.map(TabSession.CodexFallbackOrigin.mcp) ?? .manual,
                dispatchTicket: dispatchTicket,
                stopFence: producerStopFence,
                isLocalUserInput: isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
            )
            // The exact run a managed steer was classified to steer. If it settles before dispatch,
            // the steer is withdrawn rather than becoming a new turn outside the durable idle path.
            let managedSteerRunID = session.runID
            let managedSteerAttemptID = session.activeRunAttemptID
            let composerStart = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
                ? session.composerStartCancellation : nil
            composerStart?.retainProducer()
            Task {
                defer { composerStart?.releaseProducer() }
                // This producer owns every rollback decision. Close only after those decisions,
                // including serial-gate cancellation that deliberately retains the row.
                defer { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
                var handedOffToSerialDispatch = false
                defer {
                    if !handedOffToSerialDispatch {
                        session.codexDispatchSerialGate.cancel(dispatchTicket)
                    }
                }
                if let codexAttemptID {
                    guard await session.codexSteerAckTracker.awaitDispatchAuthorization(
                        attemptID: codexAttemptID
                    ) else {
                        removeOptimisticCodexRow(reason: "dispatch authorization did not complete")
                        return
                    }
                }
                handedOffToSerialDispatch = true
                guard await session.codexDispatchSerialGate.awaitTurn(dispatchTicket) else {
                    return
                }
                defer {
                    session.codexDispatchSerialGate.finish(dispatchTicket)
                }
                if let codexAttemptID, !session.codexSteerAckTracker.canDispatch(attemptID: codexAttemptID) {
                    removeOptimisticCodexRow(reason: "dispatch authorization expired while queued")
                    return
                }
                // A managed steer additionally re-proves its exact endpoint and the exact active run
                // at dispatch: this task runs after the serial gate, an in-place rebind in between
                // must not receive direction the grant never covered, and a run that settled in
                // between must not be restarted from here. Either refusal withdraws the row below.
                let dispatchIsCurrent = preparedTurnIsCurrent() && producerStopFence.permitsStart(of: session)
                    && managedTurn.map { turn in
                        let currentEndpoint = originalHost.workspaceActivation != nil
                            ? originalScope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID)
                            : self.agentSessionLifecycleIdentity(
                                tabID: tabID, expectedSessionID: turn.endpoint.sessionID
                            )?.monitorEndpoint(windowID: self.windowID)
                        return currentEndpoint == turn.endpoint
                            && session.runState.isActive
                            && session.runID == managedSteerRunID
                            && session.activeRunAttemptID == managedSteerAttemptID
                    } ?? true
                let sendOutcome: CodexAgentModeCoordinator.NativeSendOutcome? = if dispatchIsCurrent {
                    if let activation = originalHost.workspaceActivation {
                        if let command = try? originalScope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID) {
                            await originalHost.startCanonicalRequest(
                                command: command,
                                message: wrappedText,
                                attachments: attachmentsToSend,
                                taggedFileAttachments: providerTaggedFiles,
                                codexFallbackContext: fallbackContext,
                                autoEffortSelection: autoEffortSelection,
                                options: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence),
                                outcome: nil,
                                providerSwitchPreparation: acceptedSwitchPreparation
                            )
                        } else {
                            .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
                        }
                    } else if self.runtimeHost === originalHost {
                        await self.startAgentRun(
                            tabID: tabID,
                            initialMessage: wrappedText,
                            attachments: attachmentsToSend,
                            taggedFileAttachments: providerTaggedFiles,
                            codexFallbackContext: fallbackContext,
                            appliedWorkflow: activeWorkflow,
                            autoEffortSelection: autoEffortSelection,
                            directStartOptions: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence),
                            providerSwitchPreparation: acceptedSwitchPreparation
                        )
                    } else {
                        .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
                    }
                } else {
                    .preDispatchRejected(
                        message: "Codex did not send because the tab session changed before provider dispatch."
                    )
                }
                if sendOutcome?.didSend != true, codexAttemptID != nil {
                    removeOptimisticCodexRow(reason: "send outcome was not accepted or durably queued")
                }
                let rejectedManualSubmissionMessage: String? = switch sendOutcome {
                case let .preDispatchRejected(message)?:
                    message
                case .cancelled?:
                    "Codex send was cancelled before provider dispatch."
                default:
                    nil
                }
                if let rejectedManualSubmissionMessage,
                   codexAttemptID == nil
                {
                    // The dispatch ticket remains held through this synchronous
                    // rollback/restore, so the next queued send cannot observe
                    // partially restored state.
                    recoverRejectedPreparedTurn(
                        draftText: composerStart?.didRestoreDraft == true ? "" : fallbackContext.draftText,
                        message: rejectedManualSubmissionMessage
                    )
                } else {
                    // Any retained or durably accepted optimistic submission is
                    // the new timer baseline for later rollback.
                    session.deferredActiveAgentRunTimerRollback = nil
                }
                guard let codexAttemptID else { return }
                let terminalState: CodexSteerAckTracker.TerminalState = switch sendOutcome {
                case .sent:
                    .steerAccepted
                case let .queuedFallback(queueID, _):
                    .durablyQueued(queueID: queueID)
                case let .preDispatchRejected(message):
                    .failed(message: message)
                case let .stale(reason):
                    .stale(reason: reason)
                case .cancelled:
                    .cancelled
                case let .failed(message):
                    .failed(message: message)
                case nil:
                    .stale(reason: "Codex steer could not be delivered because the runtime changed before send started.")
                }
                session.codexSteerAckTracker.resolve(
                    attemptID: codexAttemptID,
                    state: terminalState
                )
            }
            return UserTurnSubmissionResult.submitted
        }

        if route == .restartClaudeForImages {
            let producerStopFence = stopFence ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            Task { [weak self, weak session] in
                guard let self, let session else { return }
                defer { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
                #if DEBUG
                    defer { test_claudeAttachmentRestartFinished?() }
                #endif
                @MainActor func restoreIfStopped() {
                    recoverRejectedPreparedTurn(
                        draftText: restorationDraftText,
                        message: "This scheduled run was cancelled before dispatch."
                    )
                }
                guard runtimeHost === originalHost, preparedTurnIsCurrent(), producerStopFence.permitsStart(of: session)
                else {
                    restoreIfStopped()
                    return
                }
                await cancelAgentRun(tabID: tabID, origin: .internalLifecycle)
                #if DEBUG
                    await test_afterClaudeAttachmentSelfCancel?()
                #endif
                // This submission itself issued one Stop; any additional Stop invalidates it.
                guard runtimeHost === originalHost, preparedTurnIsCurrent(),
                      session.persistentSessionBindingIdentity == producerStopFence.binding,
                      session.stopState.cancellationCount == producerStopFence.cancellationCount + 1
                else {
                    restoreIfStopped()
                    return
                }
                let resumedFence = AgentRunStartStopFence(session: session)
                await startAgentRun(
                    tabID: tabID,
                    initialMessage: wrappedText,
                    attachments: attachmentsToSend,
                    taggedFileAttachments: providerTaggedFiles,
                    appliedWorkflow: activeWorkflow,
                    autoEffortSelection: autoEffortSelection,
                    directStartOptions: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: resumedFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                    providerSwitchPreparation: acceptedSwitchPreparation
                )
            }
            return UserTurnSubmissionResult.submitted
        }
        if route == .waitingInstruction {
            dispatchWaitingInstruction()
            return .submitted
        }

        // Managed steering must remain tied to its original live provider path.
        if let managedTurn, route != .steer(.claudeNativeInterrupt), route != .steer(.acpPrompt) {
            withdrawAgentSessionLinkManagedTurn(
                managedTurn,
                userItemID: userItem.id,
                session: session,
                tabID: tabID,
                anchorRollback: turnRuntimeAnchorRollback
            )
            return .submitted
        }

        if route == .start {
            let producerStopFence = stopFence ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            let composerStart = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
                ? session.composerStartCancellation : nil
            composerStart?.retainProducer()
            Task {
                defer { composerStart?.releaseProducer() }
                let draftText = composerStart?.didRestoreDraft == true ? "" : restorationDraftText
                if let activation = originalHost.workspaceActivation {
                    guard preparedTurnIsCurrent(),
                          let command = try? originalScope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)
                    else {
                        recoverRejectedPreparedTurn(draftText: draftText, message: Self.staleComposerSubmitTargetMessage)
                        return
                    }
                    let outcome = await originalHost.startCanonicalRequest(
                        command: command,
                        message: wrappedText,
                        attachments: attachmentsToSend,
                        taggedFileAttachments: providerTaggedFiles,
                        codexFallbackContext: nil,
                        autoEffortSelection: autoEffortSelection,
                        options: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                        outcome: nil,
                        providerSwitchPreparation: acceptedSwitchPreparation
                    )
                    if case let .preDispatchRejected(message)? = outcome {
                        recoverRejectedPreparedTurn(
                            draftText: composerStart?.didRestoreDraft == true ? "" : restorationDraftText,
                            message: message
                        )
                    }
                    return
                }
                guard runtimeHost === originalHost, preparedTurnIsCurrent() else {
                    recoverRejectedPreparedTurn(draftText: draftText, message: Self.staleComposerSubmitTargetMessage)
                    return
                }
                let outcome = await startAgentRun(
                    tabID: tabID,
                    initialMessage: wrappedText,
                    attachments: attachmentsToSend,
                    taggedFileAttachments: providerTaggedFiles,
                    appliedWorkflow: activeWorkflow,
                    autoEffortSelection: autoEffortSelection,
                    directStartOptions: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                    providerSwitchPreparation: acceptedSwitchPreparation
                )
                if case let .preDispatchRejected(message)? = outcome, isLocalComposerInput, !attachmentsToSend.isEmpty, composerStart?.isWithdrawn != true {
                    recoverRejectedPreparedTurn(draftText: composerStart?.didRestoreDraft == true ? "" : restorationDraftText, message: message)
                }
            }
        } else if case let .steer(steering) = route {
            #if DEBUG
                if canonicalWorkspaceHostPreparation == nil, runtimeHost.workspaceActivation == nil { _ = runService }
            #endif
            let accepted = linkExecutionRuntime.submitActiveProviderSteering(
                steering,
                session: session,
                wrappedText: wrappedText,
                attachmentsToSend: attachmentsToSend,
                taggedFilesToSend: taggedFilesToSend,
                trimmedText: repromptedText == nil ? trimmedText : restorationDraftText,
                userItem: userItem,
                managedTurn: managedTurn,
                localComposerCandidate: localComposerCandidate,
                skipsSlashExpansion: providerSkipsSlashExpansion,
                providerTaggedFiles: providerTaggedFiles
            )
            if accepted {
                usageRuntime.enqueueUserTurnEstimate(message: wrappedText, attachments: attachmentsToSend, for: session)
            } else {
                session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
                if let managedTurn {
                    withdrawAgentSessionLinkManagedTurn(
                        managedTurn, userItemID: userItem.id, session: session, tabID: tabID,
                        anchorRollback: turnRuntimeAnchorRollback
                    )
                }
            }
        } else {
            usageRuntime.enqueueUserTurnEstimate(message: wrappedText, attachments: attachmentsToSend, for: session)
            // Shared follow-up queue for providers that consume queued instructions at the next turn boundary.
            let followUpStopFence = stopFence
                ?? session.composerStartCancellation?.pendingStartFence(for: session)
                ?? AgentRunStartStopFence(session: session)
            session.pendingInstructions.append(.init(
                providerText: wrappedText,
                localDraftText: managedTurn == nil ? (preparedTaggedInput == nil && repromptedText == nil ? wrappedText : restorationDraftText) : nil,
                stopFence: followUpStopFence,
                skipsSlashExpansion: providerSkipsSlashExpansion
            ))
            // Accepted retained follow-up ownership: later Stop/provider failure restores drafts,
            // not this local user row. This is not the optimistic append boundary.
            session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
        }
        return UserTurnSubmissionResult.submitted
    }

    func activeProviderSteeringRoute(
        for session: TabSession,
        attachments: [AgentFileAttachment] = []
    ) -> ActiveProviderSteeringRoute? {
        linkExecutionRuntime.inputRouting(for: session, hasImages: !attachments.isEmpty).activeSteering
    }

    struct NativeControlProgressRestoreState {
        let id: UUID
        let tabID: UUID
        let previousRunState: AgentSessionRunState
        let previousRunningStatusText: String?
        let previousRunningStatusSource: TabSession.RunningStatusSource?
        let previousActiveAgentRunStartedAt: Date?
        let wasMarkedActiveInTabs: Bool
        let progressStatusText: String
    }

    func appendOptimisticGoalObjectiveUserBubbleIfNeeded(
        action: CodexAgentModeCoordinator.GoalSlashAction?,
        session: TabSession,
        workflow: AgentWorkflowDefinition?,
        composerOrigin: AgentUserInputOrigin? = nil
    ) {
        guard case let .setObjective(objective) = action else { return }
        session.noteAcceptedTaskInput()
        let userItem = AgentChatItem.user(
            objective,
            sequenceIndex: session.nextSequenceIndex,
            workflow: workflow,
            codexGoalMode: AgentCodexGoalModeMetadata(action: .setObjective),
            isLocalControlPlaneEcho: true
        )
        session.appendItem(userItem)
        if composerOrigin == .localComposer, !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let token = session.registerLocalComposerCandidate(itemID: userItem.id, at: session.items.count - 1)
            // This control-plane echo is deliberately retained even when the native command fails.
            session.settleLocalComposerOrigin(token, disposition: .retained)
        }
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: session.tabID)
        requestUIRefresh(tabID: session.tabID, urgent: true)
    }

    func beginNativeSlashControlProgressIfNeeded(
        command: CodexAgentModeCoordinator.NativeSlashCommand,
        action: CodexAgentModeCoordinator.GoalSlashAction?,
        session: TabSession
    ) -> NativeControlProgressRestoreState? {
        guard command == .goal else { return nil }
        let progressText = switch action ?? .show {
        case .setObjective:
            "Setting Codex goal…"
        case .show:
            "Loading Codex goal…"
        case .pause:
            "Pausing Codex goal…"
        case .resume:
            "Resuming Codex goal…"
        case .clear:
            "Clearing Codex goal…"
        }
        let id = UUID()
        let restoreState = NativeControlProgressRestoreState(
            id: id,
            tabID: session.tabID,
            previousRunState: session.runState,
            previousRunningStatusText: session.runningStatusText,
            previousRunningStatusSource: session.runningStatusSource,
            previousActiveAgentRunStartedAt: session.activeAgentRunStartedAt,
            wasMarkedActiveInTabs: tabsWithActiveAgentRun.contains(session.tabID),
            progressStatusText: progressText
        )
        session.nativeControlProgressID = id
        session.runState = .running
        session.setRunningStatus(progressText, source: .transport)
        setAgentRunActive(session.tabID, isActive: true)
        requestUIRefresh(tabID: session.tabID, urgent: true)
        return restoreState
    }

    private func finishNativeSlashControlProgress(
        _ restoreState: NativeControlProgressRestoreState?,
        session: TabSession?
    ) {
        guard let restoreState,
              let session,
              session.nativeControlProgressID == restoreState.id
        else { return }
        let progressStillDisplayed = session.runningStatusText == restoreState.progressStatusText
            && session.runningStatusSource == .transport
        session.nativeControlProgressID = nil
        guard progressStillDisplayed else {
            requestUIRefresh(tabID: restoreState.tabID, urgent: true)
            return
        }
        session.setRunningStatus(
            restoreState.previousRunningStatusText,
            source: restoreState.previousRunningStatusSource
        )
        if session.runState == .running {
            session.runState = restoreState.previousRunState
        }
        if restoreState.wasMarkedActiveInTabs {
            session.activeAgentRunStartedAt = restoreState.previousActiveAgentRunStartedAt
            publishActiveAgentRunStartedAt(for: restoreState.tabID, session: session)
        } else {
            setAgentRunActive(restoreState.tabID, isActive: false)
        }
        requestUIRefresh(tabID: restoreState.tabID, urgent: true)
    }

    func submitNativeSlashCommandAfterHydration(
        session: TabSession,
        bindingToken: AgentSessionRestorationBindingToken?,
        codexAttemptID: UUID?,
        invocation: ResolvedNativeSlashCommand,
        selectedWorkflowForGoal: AgentWorkflowDefinition?,
        progressRestoreState: NativeControlProgressRestoreState?
    ) async -> CodexAgentModeCoordinator.NativeSlashCommandExecutionResult? {
        let tabID = session.tabID
        defer { finishNativeSlashControlProgress(progressRestoreState, session: sessions[tabID]) }
        if let codexAttemptID {
            guard await session.codexSteerAckTracker.awaitDispatchAuthorization(attemptID: codexAttemptID) else { return nil }
        }
        guard sessions[tabID] === session, session.currentRestorationBindingToken == bindingToken else { return nil }
        let semanticRunState = progressRestoreState?.previousRunState ?? session.runState
        if !semanticRunState.isActive || (session.activeAgentSessionID != nil && !session.hasLoadedPersistedState) {
            await prepareSessionForRunStart(tabID: tabID, session: session)
        }
        guard sessions[tabID] === session, session.currentRestorationBindingToken == bindingToken else { return nil }
        if let codexAttemptID, !session.codexSteerAckTracker.canDispatch(attemptID: codexAttemptID) { return nil }
        if let message = session.operationAdmissionFailureMessage { return .failed(message) }
        if invocation.command == .compact { _ = runService }
        let result = await codexCoordinator.executeNativeSlashCommand(
            invocation.command,
            argumentsText: invocation.argumentsText,
            session: session,
            selectedWorkflowForGoal: selectedWorkflowForGoal,
            semanticRunStateForControlCommand: progressRestoreState?.previousRunState
        )
        guard sessions[tabID] === session,
              session.currentRestorationBindingToken == bindingToken,
              session.operationAdmissionFailureMessage == nil else { return nil }
        switch result {
        case let .succeeded(message):
            let item = AgentChatItem.system(message, sequenceIndex: session.nextSequenceIndex)
            session.appendItem(item)
        case let .failed(message):
            let item = AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex)
            session.appendItem(item)
        }
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: tabID)
        return result
    }

    func resolvedNativeSlashCommand(
        in text: String,
        session: TabSession,
        destination: AgentProviderKind? = nil
    ) -> ResolvedNativeSlashCommand? {
        guard let (command, token) = AgentSessionProviderInputRuntime.nativeCodexCommand(
            in: text, provider: destination ?? session.selectedAgent
        ) else { return nil }
        let argumentsText = (text as NSString)
            .substring(with: token.argumentsRange)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ResolvedNativeSlashCommand(command: command, token: token, argumentsText: argumentsText)
    }

    func composeProviderSwitchPreviewDraft(_ composition: ProviderSwitchComposition, destination: AgentProviderKind, session: TabSession) -> String {
        let invocation = resolvedNativeSlashCommand(in: composition.draft, session: session, destination: destination)
        let native = invocation.flatMap { $0.command.behavior == .userTurnWrapper ? prepareNativeSlashPreparedUserTurn($0) : nil }
        return composeOrdinaryUserTurnText(
            native?.providerText ?? composition.draft,
            computerUseArmed: native == nil && composition.computerUseArmed,
            includesInterview: composition.includesInterview,
            workflow: composition.workflow, includeBuiltInCleanupGuidance: composition.includeCleanupGuidance
        )
    }

    func prepareNativeSlashPreparedUserTurn(
        _ invocation: ResolvedNativeSlashCommand
    ) -> NativeSlashPreparedUserTurn {
        switch invocation.command {
        case .computerUse:
            NativeSlashPreparedUserTurn(
                command: invocation.command,
                argumentsText: invocation.argumentsText,
                providerText: CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: invocation.argumentsText),
                bubbleWorkflow: CodexComputerUseWorkflow.bubbleWorkflowDefinition(),
                shouldEnableCodexComputerUse: true
            )
        case .compact, .goal:
            NativeSlashPreparedUserTurn(
                command: invocation.command,
                argumentsText: invocation.argumentsText,
                providerText: invocation.argumentsText,
                bubbleWorkflow: nil,
                shouldEnableCodexComputerUse: false
            )
        }
    }

    func validateNativeSlashCommandUsage(
        _ invocation: ResolvedNativeSlashCommand,
        session: TabSession,
        attachments: [AgentFileAttachment],
        taggedFiles: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        deferComputerUseRuntimeCheckUntilArming: Bool = false
    ) -> UserTurnSubmissionResult? {
        let argumentsText = invocation.argumentsText
        if activeWorkflow != nil,
           invocation.command.behavior == .userTurnWrapper
        {
            return .blocked(message: "/\(invocation.command.rawValue) is a Codex native workflow that starts its own provider turn. Clear the selected prompt workflow before using it.")
        }
        if !attachments.isEmpty || !taggedFiles.isEmpty {
            let suffix = invocation.command == .computerUse ? " yet" : ""
            return .blocked(message: "The /\(invocation.command.rawValue) command cannot be used with attachments or tagged files\(suffix).")
        }
        switch invocation.command {
        case .compact:
            if !argumentsText.isEmpty {
                return .blocked(message: "/compact does not take arguments.")
            }
        case .goal:
            if case let .setObjective(objective) = CodexAgentModeCoordinator.goalSlashAction(from: argumentsText) {
                if let message = CodexAgentModeCoordinator.goalObjectiveValidationMessage(objective) {
                    return .blocked(message: message)
                }
                if let activeWorkflow {
                    if case let .unavailable(reason) = effectiveWorkflowAvailability(for: activeWorkflow, session: session) {
                        return .blocked(message: reason.message)
                    }
                    let includeBuiltInCleanupGuidance = GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
                    switch CodexAgentModeCoordinator.composeGoalObjective(
                        rawObjective: objective,
                        selectedWorkflow: activeWorkflow,
                        housekeeping: runtimeHost.effectiveWorkflowRouteToolSupport.workflowHousekeeping(enabled: includeBuiltInCleanupGuidance)
                    ) {
                    case .success:
                        break
                    case let .failure(message):
                        return .blocked(message: message)
                    }
                }
            }
        case .computerUse:
            break
        }
        let shouldCheckAvailability = invocation.command == .computerUse
            || session.activeAgentSessionID == nil
            || session.hasLoadedPersistedState
        if shouldCheckAvailability,
           let availabilityMessage = codexCoordinator.nativeSlashCommandAvailabilityMessage(
               invocation.command,
               argumentsText: argumentsText,
               session: session,
               deferComputerUseRuntimeCheckUntilArming: deferComputerUseRuntimeCheckUntilArming
           )
        {
            return .blocked(message: availabilityMessage)
        }
        return nil
    }

    func validateSlashSkillUsage(
        in text: String,
        activeWorkflow: AgentWorkflowDefinition?,
        agentKind: AgentProviderKind
    ) -> UserTurnSubmissionResult? {
        let invocations = providerInputRuntime.resolvedSlashSkillInvocations(in: text, agentKind: agentKind)
        guard !invocations.isEmpty else {
            return nil
        }
        if invocations.count > 1 {
            return .blocked(message: "Only one /skill can be used per message.")
        }
        if activeWorkflow != nil {
            return .blocked(message: "Use either a selected workflow or a /skill, not both.")
        }
        return nil
    }

    private func shouldSignalMCPInstructionDeliveredAfterOptimisticSubmit(for session: TabSession) -> Bool {
        guard session.mcpControlContext != nil,
              session.runState == .running,
              !session.isMCPInstructionDispatchInProgress
        else {
            return false
        }
        return mcpActiveInstructionDeliverySignalTiming(for: session) == .afterOptimisticSubmit
    }

    private func mcpActiveInstructionDeliverySignalTiming(
        for session: TabSession
    ) -> MCPActiveInstructionDeliverySignalTiming {
        switch activeProviderSteeringRoute(for: session) {
        case .claudeNativeInterrupt, .acpPrompt:
            .afterProviderSend
        case nil:
            session.selectedAgent == .codexExec
                ? .afterProviderSend
                : .afterOptimisticSubmit
        }
    }

    #if DEBUG
        static func test_mcpActiveInstructionDeliverySignalTiming(
            selectedAgent: AgentProviderKind,
            hasNativeSteeringRoute: Bool
        ) -> MCPActiveInstructionDeliverySignalTiming {
            if hasNativeSteeringRoute {
                return .afterProviderSend
            }
            return selectedAgent == .codexExec
                ? .afterProviderSend
                : .afterOptimisticSubmit
        }
    #endif

    static let attachmentPathNoteHeader = AgentSessionProviderInputRuntime.attachmentPathNoteHeader

    @MainActor
    private func autoSelectTaggedFilesForTurn(
        tabID: UUID,
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) {
        guard Self.shouldAttemptTaggedFileAutoSelection(
            text: text,
            taggedFileAttachments: taggedFileAttachments
        ) else {
            return
        }

        Task { @MainActor [weak self] in
            await self?.promoteSelectionPathsToFullContext(
                tabID: tabID,
                rawPaths: Self.taggedSelectionRawPaths(text: text, taggedFileAttachments: taggedFileAttachments)
            )
        }
    }

    private static func taggedSelectionRawPaths(
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) -> [String] {
        var rawPaths: [String] = []
        rawPaths.reserveCapacity(AgentSessionProviderInputRuntime.extractTaggedPaths(from: text).count + taggedFileAttachments.count)
        rawPaths.append(contentsOf: AgentSessionProviderInputRuntime.extractTaggedPaths(from: text))
        rawPaths.append(contentsOf: taggedFileAttachments.map(\.relativePath))
        return rawPaths
    }

    @MainActor
    func promoteSelectionPathsToFullContext(
        tabID: UUID,
        rawPaths: [String]
    ) async {
        guard !rawPaths.isEmpty,
              let promptManager,
              let workspaceManager
        else {
            return
        }

        let store = promptManager.workspaceFileContextStore
        let lookupContext = await agentWorkspaceLookupContext(tabID: tabID, session: session(for: tabID, createIfNeeded: false))
        let resolvedPaths = await resolvedWorkspaceTaggedSelectionPaths(
            rawPaths: rawPaths,
            store: store,
            lookupContext: lookupContext
        )
        guard !resolvedPaths.isEmpty else { return }

        if promptManager.activeComposeTabID == tabID {
            workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        guard var tab = workspaceManager.composeTab(with: tabID) else { return }
        let updatedSelection = Self.selectionByPromotingPathsToFullSelection(
            tab.selection,
            paths: resolvedPaths,
            lookupContext: lookupContext
        )
        guard updatedSelection != tab.selection else { return }
        tab.selection = updatedSelection
        workspaceManager.updateComposeTabStoredOnly(tab)
    }

    static func shouldAttemptTaggedFileAutoSelection(
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) -> Bool {
        !taggedFileAttachments.isEmpty || !AgentSessionProviderInputRuntime.extractTaggedPaths(from: text).isEmpty
    }

    private func resolvedWorkspaceTaggedSelectionPaths(
        rawPaths: [String],
        store: WorkspaceFileContextStore,
        lookupContext: WorkspaceLookupContext
    ) async -> [String] {
        var normalizedPaths: [String] = []
        normalizedPaths.reserveCapacity(rawPaths.count)
        var seenInputs = Set<String>()
        for rawPath in rawPaths {
            let normalizedPath = AgentSessionProviderInputRuntime.unescapeTaggedPath(rawPath)
            guard !normalizedPath.isEmpty, seenInputs.insert(normalizedPath).inserted else { continue }
            normalizedPaths.append(normalizedPath)
        }
        guard !normalizedPaths.isEmpty else { return [] }

        let translatedPaths = normalizedPaths.map { lookupContext.translateInputPath($0) }
        let requests = translatedPaths.map {
            WorkspacePathLookupRequest(userPath: $0, profile: .mcpRead, rootScope: lookupContext.rootScope)
        }
        let lookupResults = await store.lookupPaths(requests)
        var resolvedPaths: [String] = []
        resolvedPaths.reserveCapacity(normalizedPaths.count)
        var seenResolved = Set<String>()
        for translatedPath in translatedPaths {
            guard let file = lookupResults[translatedPath]?.file else { continue }
            let physicalPath = file.standardizedFullPath
            guard seenResolved.insert(physicalPath).inserted else { continue }
            resolvedPaths.append(lookupContext.displayPath(forPhysicalPath: physicalPath, display: .full))
        }
        return resolvedPaths
    }

    nonisolated static func selectionByPromotingPathsToFullSelection(
        _ selection: StoredSelection,
        paths: [String],
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) -> StoredSelection {
        let logicalSelection = lookupContext.logicalizeSelection(selection)
        let promotedPaths = StoredSelectionPathNormalization.standardizedPaths(paths)
        guard !promotedPaths.isEmpty else { return logicalSelection == selection ? selection : logicalSelection }

        let existingPaths = StoredSelectionPathNormalization.standardizedPaths(logicalSelection.selectedPaths)
        let existingSlices = StoredSelectionPathNormalization.standardizedSlices(logicalSelection.slices)
        let promotedKeys = Set(promotedPaths.map { physicalizedSelectionKey($0, lookupContext: lookupContext) })

        var mergedPaths = existingPaths
        var seen = Set(existingPaths.map { physicalizedSelectionKey($0, lookupContext: lookupContext) })
        for path in promotedPaths where seen.insert(physicalizedSelectionKey(path, lookupContext: lookupContext)).inserted {
            mergedPaths.append(path)
        }

        let filteredSlices = existingSlices.filter {
            !promotedKeys.contains(physicalizedSelectionKey($0.key, lookupContext: lookupContext))
        }

        let normalizedSelection = StoredSelection(
            selectedPaths: existingPaths,
            manualCodemapPaths: logicalSelection.manualCodemapPaths,
            slices: existingSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
        let updatedSelection = StoredSelection(
            selectedPaths: mergedPaths,
            manualCodemapPaths: logicalSelection.manualCodemapPaths.filter {
                !promotedKeys.contains(physicalizedSelectionKey($0, lookupContext: lookupContext))
            },
            slices: filteredSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
        return updatedSelection == normalizedSelection && logicalSelection == selection ? selection : updatedSelection
    }

    private nonisolated static func physicalizedSelectionKey(
        _ path: String,
        lookupContext: WorkspaceLookupContext
    ) -> String {
        let translated = lookupContext.translateInputPath(path)
        let expanded = (translated as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return StandardizedPath.absolute(expanded)
        }
        return StandardizedPath.relative(expanded)
    }

    /// - Parameter ignoresPendingHandoff: when `true`, a staged handoff payload is neither prepended
    ///   nor marked staged. Used only by direct starts that must not spend the target's next local
    ///   send; every ordinary caller keeps the default.
    @MainActor
    func augmentUserMessageForProviderSend(
        _ text: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        agent: AgentProviderKind? = nil,
        session: TabSession? = nil,
        ignoresPendingHandoff: Bool = false,
        skipsSlashExpansion: Bool = false,
        onTaggedFileFailures: ([AgentSessionProviderInputRuntime.ExplicitFileFailure]) -> Void = { _ in },
        shouldPublishCatalog: @MainActor () -> Bool = { true }
    ) async -> String {
        var taggedFileFailures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
        let effectiveAgent = agent ?? session?.selectedAgent ?? activeSession?.selectedAgent ?? selectedAgent
        let providerText = await providerInputRuntime.augmentUserMessage(
            text,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            agent: effectiveAgent,
            workspacePaths: currentWorkspacePaths(),
            workspace: { self.providerWorkspaceSource(tabID: session?.tabID ?? self.currentTabID, session: session) },
            session: session,
            handoff: handoffRuntime,
            ignoresPendingHandoff: ignoresPendingHandoff,
            skipsSlashExpansion: skipsSlashExpansion,
            isCurrent: shouldPublishCatalog,
            onTaggedFileFailures: { taggedFileFailures = $0 }
        )
        guard shouldPublishCatalog() else { return providerText }
        if shouldPublishCatalog(), !Task.isCancelled { onTaggedFileFailures(taggedFileFailures) }
        return providerText
    }

    var providerInputRuntime: AgentSessionProviderInputRuntime {
        if runtimeHost.workspaceActivation != nil {
            guard let input = runtimeSessionStore.installedProviderInput else {
                preconditionFailure("Compose canonical provider input before attaching presentation.")
            }
            return input
        }
        return runtimeSessionStore.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
    }

    var handoffRuntime: AgentSessionHandoffRuntime {
        _ = persistenceRuntime
        return runtimeSessionStore.handoff
    }

    /// The host supplies workspace context; exact-incarnation staging and consumption belong
    /// to the runtime. Capture before the context read, not after its suspension.
    private func prepareResumeRecoveryHandoff(for session: TabSession, command: AgentSessionRuntimeStore.Command? = nil) async -> AgentSessionHandoffRuntime.RecoveryResult {
        await linkExecutionRuntime.prepareResumeRecoveryHandoff(
            for: session,
            sourceTitle: normalizedSessionTitle(workspaceManager?.composeTabName(with: session.tabID)),
            environment: managedInputEnvironment(), command: command
        )
    }

    @MainActor
    func stageClaudeResumeRecoveryHandoffIfNeeded(for session: TabSession) async -> Bool {
        await prepareResumeRecoveryHandoff(for: session).permitsFreshSession
    }
}
