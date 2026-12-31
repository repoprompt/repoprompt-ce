import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
extension CodexAgentModeCoordinator {
    /// One local handover can span a transport restart. A successor's active thread cannot
    /// serve as evidence that this request completed startup.
    @MainActor
    final class HandoverStartup {
        let isCurrent: () -> Bool
        let reject: (String) async -> Void
        var failed = false

        init(isCurrent: @escaping () -> Bool, reject: @escaping (String) async -> Void) {
            self.isCurrent = isCurrent
            self.reject = reject
        }
    }

    private enum CodexTurnDispatchPlan {
        case start
        case steer(AgentTabSession.CodexAuthoritativeTurnIdentity)
        case fallback(CodexTurnFallbackDecision)
    }

    private func codexTurnDispatchPlan(
        wasRunAlreadyActive: Bool,
        session: AgentTabSession
    ) -> CodexTurnDispatchPlan {
        guard wasRunAlreadyActive else { return .start }
        guard let identity = session.codexAuthoritativeActiveTurn else {
            if let anonymous = session.codexAnonymousActiveTurn {
                return .fallback(.nonSteerableTurn(kind: anonymous.turnKind))
            }
            return .fallback(.activeWithoutAuthoritativeIdentity)
        }
        guard authoritativeCodexTurnIsCurrent(identity, session: session) else {
            return .fallback(.staleAuthoritativeIdentity)
        }
        if session.codexPendingSteerLifecycleReconciliation?.priorIdentity == identity {
            return .fallback(.staleAuthoritativeIdentity)
        }
        guard identity.turnKind == .user else {
            return .fallback(.nonSteerableTurn(kind: identity.turnKind))
        }
        return .steer(identity)
    }

    func steerableTurn(for session: AgentTabSession) -> AgentTabSession.CodexAuthoritativeTurnIdentity? {
        guard session.runState == .running, session.pendingApproval == nil,
              case let .steer(identity) = codexTurnDispatchPlan(wasRunAlreadyActive: true, session: session)
        else { return nil }
        return identity
    }

    /// Refusal before this send frame has changed runtime state. Exact terminal ownership
    /// permits cleanup only; a reacquired writer or successor attempt permits no mutation.
    private func codexEarlySendRefusal(
        session: AgentTabSession,
        writerReceipt: AgentSessionRuntimeStore.WriterReceipt,
        ownership: AgentRunOwnership,
        attachmentReservationID: UUID?
    ) -> NativeSendOutcome? {
        let disposition = writerReceipt.disposition(for: session)
        guard disposition != .claimLost else {
            return .stale(reason: "The originating Codex writer changed while preparing the send.")
        }
        let ownsActive = session.activeRunOwnership == ownership
        let ownsTerminal = session.activeRunOwnership == nil && session.lastTerminalCommitRevision?.ownership == ownership
        guard ownsActive || ownsTerminal else {
            return .stale(reason: "The originating Codex attempt changed while preparing the send.")
        }
        if ownsActive, disposition == .current { return nil }
        if let attachmentReservationID,
           case let .reserved(storedID, _) = session.attachmentTurnState,
           storedID == attachmentReservationID
        {
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session, reservationID: attachmentReservationID, disposition: .restoreToPending
            )
        }
        return .cancelled
    }

    @discardableResult
    func sendCodexNativeMessage(
        session: AgentTabSession,
        writerReceipt: AgentSessionRuntimeStore.WriterReceipt,
        ownership: AgentRunOwnership,
        text: String,
        attachments: [AgentFileAttachment],
        fallbackContext: AgentTabSession.CodexFallbackSubmissionContext? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        attachmentReservationID: UUID? = nil,
        policyAlreadyInstalled: Bool = false,
        terminalizeRejectedSend: Bool = true,
        autoEffortSelection: AutoEffortTurnSelection? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        recoverRejectedCodexStart: (@MainActor @Sendable (AgentRunOwnership, String) async -> Void)? = nil,
        inputResourcesAreCurrent callerResourcesAreCurrent: @escaping @MainActor () -> Bool = { true },
        validateInputResources: (@MainActor () async -> Bool)? = nil,
        inputAttemptChanged: (@MainActor (Bool) -> Void)? = nil
    ) async -> NativeSendOutcome {
        let requiredSteerTurn = fallbackContext?.requiredSteerTurn
        let inputResourcesAreCurrent: @MainActor () -> Bool = {
            (requiredSteerTurn == nil || self.steerableTurn(for: session) == requiredSteerTurn)
                && callerResourcesAreCurrent() && providerLaunchInput?.isCurrent(for: session) != false
                && fallbackContext?.externalInputFence?.isCurrent() != false
        }
        guard inputResourcesAreCurrent() else { return .preDispatchRejected(message: "The input resource generation changed before Codex dispatch.") }
        if let refusal = codexEarlySendRefusal(
            session: session, writerReceipt: writerReceipt, ownership: ownership,
            attachmentReservationID: attachmentReservationID
        ) { return refusal }
        if let message = session.operationAdmissionFailureMessage {
            return .preDispatchRejected(message: message)
        }
        let effectiveStopFence = stopFence ?? fallbackContext?.stopFence ?? AgentRunStartStopFence(session: session)
        guard effectiveStopFence.permitsStart(of: session) else { return .cancelled }
        logCodex("[AgentModeVM] sendCodexNativeMessage called for tab \(session.tabID)")
        let isSelfNote = selfCompactDispatchID?.stage == .note
        let computerUseActivationID = session.pendingCodexComputerUseActivation?.id
        if computerUseActivationID != nil || session.codexControllerFeatureState?.computerUseEnabled == true {
            guard !isSelfNote else {
                return .preDispatchRejected(message: "Computer Use does not accept self-compaction notes for the existing operation.")
            }
        }
        if isSelfNote {
            guard let selfCompactDispatchID,
                  session.selfCompactNoteDispatchIsCurrent(selfCompactDispatchID),
                  let active = session.selfCompactState.active,
                  active.id == selfCompactDispatchID.requestID,
                  active.phase == .dispatchingNote,
                  active.owner?.matchesLocalBinding(session) == true,
                  active.compactProviderConversation == session.codexConversationID,
                  text == AgentSelfCompactNoteEnvelope.frame(active.note),
                  attachments.isEmpty,
                  fallbackContext == nil
            else { return .preDispatchRejected(message: "Continuation note admission changed before Codex dispatch.") }
        }
        func parkedNoteForCurrentBinding() -> (dispatchID: AgentSelfCompactionDispatchID, frame: String)? {
            var state = session.selfCompactState
            if state.cancelStaleParkedNote(for: session) {
                session.selfCompactState = state
                persistenceRuntime?.scheduleSave(for: session)
            }
            guard let parked = session.selfCompactState.parkedNote,
                  session.selfCompactNoteDispatchIsCurrent(parked.dispatchID)
            else { return nil }
            return parked
        }
        let auditTurnID = fallbackContext?.optimisticUserItemID
            ?? session.pendingTurnRuntimeAnchors.first?.userItemID
        let wasRunAlreadyActive = session.runState.isActive
        var attemptedPhysicalSend = false {
            didSet {
                inputAttemptChanged?(attemptedPhysicalSend)
                if attemptedPhysicalSend { providerLaunchInput?.dispatchObservation?.beginAttempt() }
            }
        }
        var preparedSteerAuthRetryTurn: AgentTabSession.CodexPendingAuthRetryTurn?
        var unconfirmedSteerRetry = false
        var unattemptedSteerOutcome: NativeSendOutcome = requiredSteerTurn == nil
            ? .cancelled : .preDispatchRejected(message: "The active turn changed before Codex could steer it.")
        let sendRunAttemptIDAtEntry = session.activeRunAttemptID
        let activeSendRunID = wasRunAlreadyActive ? session.runID : nil
        let activeSendRunAttemptID = wasRunAlreadyActive ? session.activeRunAttemptID : nil
        let shouldDrainActiveAgentRunWaits = fallbackContext?.origin.isMCP != true
        if let activeSendRunID, shouldDrainActiveAgentRunWaits {
            #if DEBUG
                testCodexSendObserverWaitEntered?()
            #endif
            do {
                try await session.awaitObserverWaitRelease(
                    runID: activeSendRunID, runAttemptID: activeSendRunAttemptID
                )
            } catch {
                if let refusal = codexEarlySendRefusal(
                    session: session, writerReceipt: writerReceipt, ownership: ownership,
                    attachmentReservationID: attachmentReservationID
                ) { return refusal }
                attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session, reservationID: attachmentReservationID, disposition: .restoreToPending
                )
                return .cancelled
            }
            if let refusal = codexEarlySendRefusal(
                session: session, writerReceipt: writerReceipt, ownership: ownership,
                attachmentReservationID: attachmentReservationID
            ) { return refusal }
            let normalizedDraftText = fallbackContext?.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
            let steeringMessage = normalizedDraftText?.isEmpty == false ? normalizedDraftText : nil
            let drained = await activeAgentRunWaitDrain(
                activeSendRunID,
                activeSendRunAttemptID,
                "codex-native-active-send",
                steeringMessage
            )
            if let refusal = codexEarlySendRefusal(
                session: session, writerReceipt: writerReceipt, ownership: ownership,
                attachmentReservationID: attachmentReservationID
            ) { return refusal }
            if Task.isCancelled {
                attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session,
                    reservationID: attachmentReservationID,
                    disposition: .restoreToPending
                )
                return .cancelled
            }
            guard drained else {
                let message = "Codex did not send because child agent_run.wait scopes did not drain after steering wake."
                logCodex("[AgentModeVM] sendCodexNativeMessage: \(message)")
                attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session,
                    reservationID: attachmentReservationID,
                    disposition: .restoreToPending
                )
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                persistenceRuntime?.scheduleSave(for: session)
                return .preDispatchRejected(message: message)
            }
            guard session.runID == activeSendRunID,
                  requiredSteerTurn == nil || inputResourcesAreCurrent(),
                  session.runState.isActive,
                  session.selectedAgent == .codexExec
            else {
                let message = "Codex did not send because the active run changed while waiting for child agent_run.wait scopes to drain."
                attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session,
                    reservationID: attachmentReservationID,
                    disposition: .restoreToPending
                )
                return .preDispatchRejected(message: message)
            }
        }
        let pendingWindowChange = !wasRunAlreadyActive && session.codexContextWindowRequiresReconnect(defaults: preferenceDefaults)
            && hasPendingCodexInteraction(for: session)
        if pendingWindowChange || hasCodexStartupClaim(for: session) {
            let message = pendingWindowChange
                ? "Resolve the pending Codex request before changing the context window."
                : "Codex did not send because thread routing is still being confirmed."
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: attachmentReservationID,
                disposition: .restoreToPending
            )
            return .preDispatchRejected(message: message)
        }
        let hadResumeEligibleCodexHistoryBeforeSend = session.hasResumeEligibleCodexHistory
        session.waitingPrompt = nil
        clearCodexNativeToolLiveness(session)
        setRunningStatus("Initializing…", source: .transport, session: session, urgent: true)
        session.runState = .running
        let sendStartedAt = Date()
        session.codexLastEventAt = sendStartedAt
        recordCodexWatchdogProgress(for: session, at: sendStartedAt)
        presentationRuntime.setAgentRunActive(session, isActive: true)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        cancelCodexIdleShutdown(for: session.tabID)

        func turnSelection() -> (model: String?, reasoningEffort: String?, serviceTier: String?, isAuto: Bool) {
            var manual = effectiveCodexSelection(for: session)
            guard !wasRunAlreadyActive,
                  let autoEffortSelection,
                  autoEffortSelection.isCurrent(
                      provider: session.selectedAgent,
                      selectedModelRaw: session.selectedModelRaw,
                      manualEffortRaw: manual.reasoningEffort,
                      configuration: modelRouterSettingsStore.autoEffortConfiguration()
                  ),
                  let baseModel = CodexModelSpecifier(raw: session.selectedModelRaw).baseModel,
                  let advertisedModel = modelOptions(for: .codexExec).first(where: {
                      CodexModelSpecifier(raw: $0.rawValue).baseModel?.caseInsensitiveCompare(baseModel) == .orderedSame
                  }),
                  AutoEffortModelPolicy.codexEfforts(
                      modelRaw: session.selectedModelRaw,
                      advertised: advertisedModel.supportedReasoningEfforts,
                      catalogRecords: { CodexDynamicModelStore.load() }
                  ).contains(autoEffortSelection.effortRaw)
            else { return (manual.model, manual.reasoningEffort, manual.serviceTier, false) }
            manual.reasoningEffort = autoEffortSelection.effortRaw
            return (manual.model, manual.reasoningEffort, manual.serviceTier, true)
        }
        let initialSelection = turnSelection()
        let selection = (
            model: initialSelection.model,
            reasoningEffort: initialSelection.reasoningEffort,
            serviceTier: initialSelection.serviceTier
        )
        let priorAuthRetryTurn = session.codexPendingAuthRetryTurn
        if !isSelfNote { session.codexPendingAuthRetryTurn = .init(
            text: text,
            attachments: attachments,
            model: selection.model,
            reasoningEffort: selection.reasoningEffort,
            serviceTier: selection.serviceTier,
            attachmentReservationID: attachmentReservationID,
            expectedTurnID: wasRunAlreadyActive
                ? session.codexAuthoritativeActiveTurn?.turnID
                : nil,
            auditTurnID: auditTurnID,
            autoEffortApplied: initialSelection.isAuto,
            externalInputFence: fallbackContext?.externalInputFence ?? providerLaunchInput?.dispatchFence
        ) }
        let submissionID = isSelfNote ? nil : session.codexPendingAuthRetryTurn?.submissionID
        func ownsAuthRetryTurn() -> Bool {
            submissionID != nil && session.codexPendingAuthRetryTurn?.submissionID == submissionID
        }
        func clearSubmittedAuthTurn() {
            if ownsAuthRetryTurn() { session.codexPendingAuthRetryTurn = nil }
        }

        let handoffRevision = session.pendingHandoffRevision
        let handoverStartup = recoverRejectedCodexStart.map { recover in
            HandoverStartup(isCurrent: {
                writerReceipt.disposition(for: session) == .current && session.activeRunOwnership == ownership
                    && session.pendingHandoffRevision == handoffRevision && effectiveStopFence.permitsStart(of: session)
                    && inputResourcesAreCurrent()
            }, reject: { message in await recover(ownership, message) })
        }
        await ensureCodexNativeSession(
            session: session,
            policyAlreadyInstalled: policyAlreadyInstalled,
            allowMissingRolloutFallback: !isSelfNote,
            deferReconnectForCurrentActiveTurn: wasRunAlreadyActive,
            startingNewTurn: !wasRunAlreadyActive,
            skipResumeWhenNoPriorCodexHistory: !isSelfNote && !wasRunAlreadyActive && !hadResumeEligibleCodexHistoryBeforeSend,
            providerLaunchInput: providerLaunchInput,
            handoverStartup: handoverStartup
        )
        if handoverStartup != nil, writerReceipt.disposition(for: session) == .claimLost || session.activeRunOwnership != ownership {
            return .stale(reason: "Codex startup was superseded before turn dispatch.")
        }
        if Task.isCancelled {
            // The run was cancelled during startup — e.g. while the MCP routing wait was suspended. The
            // controller may still report an active thread before the run's cancellation machinery
            // invalidates it, so re-check cancellation here rather than trusting the controller guard,
            // and unwind without dispatching a first turn. Cancellation owns the terminal state, so this
            // publishes no failure.
            clearSubmittedAuthTurn()
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: attachmentReservationID,
                disposition: .restoreToPending
            )
            return .cancelled
        }
        if session.activeRunAttemptID != sendRunAttemptIDAtEntry {
            clearSubmittedAuthTurn()
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: attachmentReservationID,
                disposition: .restoreToPending
            )
            return .stale(reason: "Codex startup was superseded before turn dispatch.")
        }
        if hasCodexStartupClaim(for: session) {
            clearSubmittedAuthTurn()
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: attachmentReservationID,
                disposition: .restoreToPending
            )
            return .preDispatchRejected(message: "Codex did not send because thread routing is still being confirmed.")
        }
        guard handoverStartup?.failed != true, let controller = session.codexController,
              controller.hasActiveThread
        else {
            logCodex("[AgentModeVM] sendCodexNativeMessage: no active thread after ensure, failing run")
            clearCodexAuthRecoveryAttempt(for: session.runID)
            clearSubmittedAuthTurn()
            let reportedFailure = session.items.last.flatMap { item -> AgentChatItem? in
                item.kind == .error && Self.isCodexNativeSessionFailureText(
                    item.text, disposition: session.codexNativeStartupDisposition
                ) ? item : nil
            }
            let message = reportedFailure?.text ?? "Codex native send failed: session not ready"
            let alreadyReportedStartFailure = reportedFailure != nil
            if !alreadyReportedStartFailure, handoverStartup?.failed != true {
                markCodexReconnectNeeded(for: session, source: "send-no-active-thread")
            }
            if terminalizeRejectedSend {
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: "send-no-active-thread",
                    errorMessage: alreadyReportedStartFailure ? nil : message,
                    notifyOnCompleted: false,
                    deleteDeferredFilesWhenFailureHasNoInFlight: false
                )
            } else {
                attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session,
                    reservationID: attachmentReservationID,
                    disposition: .restoreToPending
                )
                if !alreadyReportedStartFailure {
                    session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
                }
                setRunningStatus(nil, source: nil, session: session)
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                persistenceRuntime?.scheduleSave(for: session)
            }
            return .failed(message: message)
        }

        guard await validateCodexComputerUseScope(session: session, controller: controller, activationID: computerUseActivationID) else {
            clearSubmittedAuthTurn()
            attachmentRuntime?.finalizeAttachmentsForTurn(for: session, reservationID: attachmentReservationID, disposition: .restoreToPending)
            return .preDispatchRejected(message: CodexComputerUseWorkflow.ineligibleMessage)
        }

        func finalizeRejectedSend(message: String, reason: String) async {
            // Once a retry may have reached the provider, keep its files on disk
            // without offering them again. Never settle another turn by a nil ID.
            if unconfirmedSteerRetry, let attachmentReservationID {
                attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session, reservationID: attachmentReservationID, disposition: .keepFiles
                )
            }
            if terminalizeRejectedSend {
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: reason,
                    errorMessage: message,
                    notifyOnCompleted: false
                )
            } else {
                if !unconfirmedSteerRetry {
                    attachmentRuntime?.finalizeAttachmentsForTurn(
                        for: session, reservationID: attachmentReservationID, disposition: .restoreToPending
                    )
                }
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
                setRunningStatus(nil, source: nil, session: session)
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                persistenceRuntime?.scheduleSave(for: session)
            }
        }

        guard let sendRunID = session.runID else {
            clearSubmittedAuthTurn()
            let message = "Codex native send failed: run not ready"
            await finalizeRejectedSend(message: message, reason: "send-no-run")
            return .failed(message: message)
        }

        let dispatchPlan = codexTurnDispatchPlan(
            wasRunAlreadyActive: wasRunAlreadyActive,
            session: session
        )
        if isSelfNote {
            guard case .start = dispatchPlan,
                  session.selfCompactState.active?.compactProviderConversation == session.codexConversationID
            else {
                return .preDispatchRejected(message: "Codex could not start the continuation note on its original thread.")
            }
        }
        if case let .fallback(decision) = dispatchPlan {
            // Native preparation above can suspend. Queue only for the originally admitted writer.
            if let refusal = codexEarlySendRefusal(
                session: session, writerReceipt: writerReceipt, ownership: ownership,
                attachmentReservationID: attachmentReservationID
            ) { return refusal }
            guard inputResourcesAreCurrent() else {
                return .preDispatchRejected(message: "The input admission changed before Codex fallback.")
            }
            if isSelfNote {
                return .preDispatchRejected(message: "Codex did not send the continuation note because a direct turn was unavailable.")
            }
            clearSubmittedAuthTurn()
            return enqueueCodexFallback(
                session: session,
                context: fallbackContext,
                text: text,
                attachments: attachments,
                selection: selection,
                autoEffortApplied: initialSelection.isAuto,
                attachmentReservationID: attachmentReservationID,
                reason: decision,
                controller: controller,
                stopFence: effectiveStopFence,
                launchFence: providerLaunchInput?.dispatchFence
            )
        }

        // Independent steers can overlap in one run. Only a bounded retry shares its ID.
        let promptDispatchID: AgentSessionLinkPromptDispatchID = if case .steer = dispatchPlan {
            .codexNativeSend(UUID())
        } else {
            .codexNativeSend(sendRunID)
        }
        let expectedControllerID = ObjectIdentifier(controller)
        var routeReadiness: AgentSessionLinkExecutionRuntime.ProviderInputRouteReadiness = if isSelfNote {
            .notRequired
        } else {
            await linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
        }
        guard routeReadiness.allowsDispatch else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: promptDispatchID
            )
            clearSubmittedAuthTurn()
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: attachmentReservationID,
                disposition: .restoreToPending
            )
            if routeReadiness == .cancelled {
                return .cancelled
            }
            let message = switch routeReadiness {
            case .superseded:
                "Codex did not send because RepoPrompt MCP route qualification was superseded before provider dispatch. Your message was restored."
            case .unavailable:
                "Codex did not send because RepoPrompt MCP route qualification was unavailable. Your message was restored."
            case .cancelled, .notRequired, .ready:
                preconditionFailure("non-rejection route outcome entered rejection message path")
            }
            guard linkExecutionRuntime?.ownsSession(session) == true else {
                return .stale(reason: message)
            }
            if terminalizeRejectedSend {
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: "send-route-unavailable",
                    errorMessage: message,
                    notifyOnCompleted: false,
                    deleteDeferredFilesWhenFailureHasNoInFlight: false
                )
            }
            return .preDispatchRejected(message: message)
        }
        #if DEBUG
            if let afterReadiness = linkExecutionRuntime?.test_agentSessionLinkAfterProviderInputRouteReadiness {
                await afterReadiness()
            }
        #endif
        if !isSelfNote, routeReadiness == .notRequired,
           linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) != true
        {
            routeReadiness = await linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
        }
        let inputRouteIsCurrent = isSelfNote || linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) == true
        guard session.runID == sendRunID,
              session.codexController.map(ObjectIdentifier.init) == expectedControllerID,
              inputRouteIsCurrent
        else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: promptDispatchID
            )
            clearSubmittedAuthTurn()
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: attachmentReservationID,
                disposition: .restoreToPending
            )
            if Task.isCancelled {
                return .cancelled
            }
            let message = if inputRouteIsCurrent {
                "Codex did not send because the provider route changed before dispatch. Your message was restored."
            } else {
                "Codex did not send because the RepoPrompt MCP route changed before dispatch. Your message was restored."
            }
            guard linkExecutionRuntime?.ownsSession(session) == true else {
                return .stale(reason: message)
            }
            if terminalizeRejectedSend {
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: inputRouteIsCurrent ? "send-route-changed" : "send-mcp-route-changed",
                    errorMessage: message,
                    notifyOnCompleted: false,
                    deleteDeferredFilesWhenFailureHasNoInFlight: false
                )
            }
            return .preDispatchRejected(message: message)
        }

        // Cross-window oversight supplement, composed at the last possible moment before the
        // physical dispatch. Fallback plans returned above without composing, so a queued entry keeps
        // undecorated provider text and renders against the membership revision that is current when
        // it actually drains. A first-turn project-hook gate can suspend for review, so its branch
        // prepares only after that gate settles; steering prepares immediately. Both the initial
        // steer and its bounded expected-turn retry send the same rendered string.
        var monitoring: AgentSessionLinkDecoratedProviderText?
        // All bounded retries retain the shared lifetime through their last possible acceptance.
        // Auth replay only reattaches an acknowledged auto-wake claim; it never accepts it again.
        // Guard against race: if the turn ended before provider input release, bail out.
        var releasedMonitoringClaim: AgentSessionLinkOutboundPromptClaim?
        defer { session.oversight.releaseOverseerMessages(for: promptDispatchID) }
        func acceptMonitoring() {
            linkExecutionRuntime?.acceptAgentSessionLinkDispatch(
                session: session, context: monitoring?.dispatchContext, claim: releasedMonitoringClaim
            )
        }
        var oracleAwareness: OracleBackgroundAwareness.Reservation?
        defer { session.oracleBackgroundAwareness.release(oracleAwareness) }
        var acquiredAgentSessionLinkPhysicalDispatch = false
        var failedStartOwner: UUID?
        let prepareAgentSessionLinkPhysicalDispatch: () async -> NativeSendOutcome? = {
            if isSelfNote {
                guard let active = session.selfCompactState.active,
                      active.id == selfCompactDispatchID?.requestID,
                      active.phase == .dispatchingNote,
                      active.owner?.matchesLocalBinding(session) == true,
                      selfCompactDispatchID.map(session.selfCompactNoteDispatchIsCurrent) == true,
                      active.compactProviderConversation == session.codexConversationID,
                      session.codexController.map(ObjectIdentifier.init) == expectedControllerID
                else { return .preDispatchRejected(message: "Continuation note scope changed before Codex dispatch.") }
                return nil
            }
            // Hook review can suspend after a link-less qualification. Upgrade only when
            // current exact membership now needs a route; never wait for tool discovery.
            let finalReadiness = if routeReadiness == .notRequired,
                                    self.linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) != true
            {
                await self.linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
            } else {
                routeReadiness
            }
            let inputRouteIsCurrent = self.linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: finalReadiness) == true
            let providerRouteIsCurrent = session.runID == sendRunID
                && session.codexController.map(ObjectIdentifier.init) == expectedControllerID
            guard providerRouteIsCurrent, inputRouteIsCurrent else {
                self.linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: promptDispatchID
                )
                clearSubmittedAuthTurn()
                self.attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session,
                    reservationID: attachmentReservationID,
                    disposition: .restoreToPending
                )
                if Task.isCancelled {
                    return .cancelled
                }
                let message = if inputRouteIsCurrent {
                    "Codex did not send because the provider route changed before dispatch. Your message was restored."
                } else {
                    "Codex did not send because the RepoPrompt MCP route changed before dispatch. Your message was restored."
                }
                guard self.linkExecutionRuntime?.ownsSession(session) == true else {
                    return .stale(reason: message)
                }
                if terminalizeRejectedSend {
                    await self.finalizeCodexRun(
                        session,
                        turnStatus: .failed,
                        reason: inputRouteIsCurrent ? "send-route-changed" : "send-mcp-route-changed",
                        errorMessage: message,
                        notifyOnCompleted: false,
                        deleteDeferredFilesWhenFailureHasNoInFlight: false
                    )
                }
                return .preDispatchRejected(message: message)
            }

            routeReadiness = finalReadiness
            let candidate = self.linkExecutionRuntime?.agentSessionLinkDecoratedProviderText(
                text,
                session: session,
                dispatchID: promptDispatchID
            )
            let requiredLaneUnavailable = candidate?.mustAbortDispatch == true
                || (candidate == nil && AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, promptDispatchID))
            guard !requiredLaneUnavailable else {
                self.linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: promptDispatchID
                )
                clearSubmittedAuthTurn()
                self.attachmentRuntime?.finalizeAttachmentsForTurn(
                    for: session,
                    reservationID: attachmentReservationID,
                    disposition: .restoreToPending
                )
                if terminalizeRejectedSend {
                    await self.finalizeCodexRun(
                        session,
                        turnStatus: .interrupted,
                        reason: "send-monitoring-lane-unavailable",
                        notifyOnCompleted: false
                    )
                }
                return .cancelled
            }
            if ownsAuthRetryTurn(), let monitoringDispatchID = candidate?.dispatchContext?.dispatchID,
               var pendingAuthTurn = session.codexPendingAuthRetryTurn
            {
                pendingAuthTurn.monitoringDispatchID = monitoringDispatchID
                pendingAuthTurn.monitoringDispatchContext = candidate?.dispatchContext
                session.codexPendingAuthRetryTurn = pendingAuthTurn
            }
            monitoring = candidate
            return nil
        }

        func acquireFinalizedAgentSessionLinkDispatch() -> Bool {
            guard !isSelfNote else { return true }
            let acquired = linkExecutionRuntime?.agentSessionLinkAcquirePhysicalDispatch(
                for: session, dispatchID: promptDispatchID
            ) ?? !AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, promptDispatchID)
            if acquired {
                acquiredAgentSessionLinkPhysicalDispatch = true
            } else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
            }
            return acquired
        }

        @MainActor func releaseParkedNoteBeforeDispatch(_ dispatchID: AgentSelfCompactionDispatchID) {
            var state = session.selfCompactState
            _ = state.noteDefinitivelyNotAttempted(dispatchID)
            session.selfCompactState = state
            persistenceRuntime?.scheduleSave(for: session)
        }

        @MainActor func ownsPhysicalSendAfterProof(allowSelfNote: Bool) -> Bool {
            // The submitting MCP task can time out or cancel independently of this producer.
            if case let .mcp(attemptID) = fallbackContext?.origin,
               !session.codexSteerAckTracker.canDispatch(attemptID: attemptID)
            {
                return false
            }
            return writerReceipt.disposition(for: session) == .current
                && inputResourcesAreCurrent() && !Task.isCancelled && effectiveStopFence.permitsStart(of: session)
                && session.runID == sendRunID && session.activeRunAttemptID == sendRunAttemptIDAtEntry
                && session.codexController.map(ObjectIdentifier.init) == expectedControllerID
                && session.pendingCodexComputerUseActivation?.id == computerUseActivationID
                && (computerUseActivationID != nil || session.codexControllerFeatureState?.computerUseEnabled != true)
                && (computerUseActivationID == nil || (session.codexControllerFeatureState?.computerUseEnabled == true && computerUseAdmissionMessage(session: session) == nil))
                && (allowSelfNote || linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) == true)
        }

        func computerUsePhysicalDispatchIsCurrent() async -> Bool {
            guard inputResourcesAreCurrent() else { return false }
            guard await validateCodexComputerUseScope(session: session, controller: controller, activationID: computerUseActivationID) else { return false }
            guard computerUseActivationID != nil else { return inputResourcesAreCurrent() }
            // The scope check suspends. Reapply the original physical route/Stop fences after it.
            return inputResourcesAreCurrent() && !Task.isCancelled
                && effectiveStopFence.permitsStart(of: session)
                && session.runID == sendRunID
                && session.activeRunAttemptID == sendRunAttemptIDAtEntry
                && session.codexController.map(ObjectIdentifier.init) == expectedControllerID
                && linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: routeReadiness) == true
        }

        do {
            setRunningStatus("Sending message…", source: .transport, session: session, urgent: true)
            switch dispatchPlan {
            case .start:
                let hookGateDispatchOwnerToken = isSelfNote ? nil : try await gateFirstTurnForProjectHooks(
                    session: session,
                    controller: controller
                )
                var dispatched = false
                do {
                    defer {
                        if let hookGateDispatchOwnerToken {
                            if !dispatched, attemptedPhysicalSend, session.codexHookGateDispatchOwnerToken == hookGateDispatchOwnerToken {
                                failedStartOwner = hookGateDispatchOwnerToken
                            }
                            session.finishCodexHookGateOwnerDispatch(
                                token: hookGateDispatchOwnerToken,
                                succeeded: dispatched
                            )
                        }
                    }
                    if let rejection = await prepareAgentSessionLinkPhysicalDispatch() {
                        return rejection
                    }
                    guard await computerUsePhysicalDispatchIsCurrent() else {
                        return .preDispatchRejected(message: CodexComputerUseWorkflow.ineligibleMessage)
                    }
                    let parkedNote = isSelfNote ? nil : parkedNoteForCurrentBinding()
                    let noteDispatchID = selfCompactDispatchID ?? parkedNote?.dispatchID
                    beginTrackedCodexUserTurn(session)
                    updateCodexStallWatchdogState(for: session)
                    logCodex("[AgentModeVM] sendCodexNativeMessage: calling controller.startUserTurn")
                    try await startCodexHookGateOwnerTurn(
                        ownerToken: hookGateDispatchOwnerToken,
                        controller: controller,
                        session: session
                    ) {
                        await controller.prepareUserTurnPermissions()
                        guard ownsPhysicalSendAfterProof(allowSelfNote: isSelfNote) else { throw CancellationError() }
                        let physicalSelection = autoEffortSelection == nil
                            ? (model: selection.model, reasoningEffort: selection.reasoningEffort, serviceTier: selection.serviceTier, isAuto: false)
                            : turnSelection()
                        if ownsAuthRetryTurn(), var pendingTurn = session.codexPendingAuthRetryTurn {
                            pendingTurn.model = physicalSelection.model
                            pendingTurn.reasoningEffort = physicalSelection.reasoningEffort
                            pendingTurn.serviceTier = physicalSelection.serviceTier
                            pendingTurn.autoEffortApplied = physicalSelection.isAuto
                            session.codexPendingAuthRetryTurn = pendingTurn
                        }
                        if let auditTurnID {
                            session.updateAutomationAudit(turnID: auditTurnID) {
                                $0.recordCodexDispatch(.start)
                            }
                            persistenceRuntime?.scheduleSave(for: session)
                        }
                        guard await computerUsePhysicalDispatchIsCurrent() else { throw CancellationError() }
                        // Bind switch evidence before optional Read proof can suspend. Upstream's
                        // finalized dispatch acquisition remains after Read, with a switch recheck.
                        guard linkExecutionRuntime?.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: promptDispatchID)
                            ?? (session.pendingHandoff.providerSwitchDelivery == nil)
                        else { throw CancellationError() }
                        if !isSelfNote {
                            guard await providerLaunchInput?.validate(for: session) ?? true,
                                  ownsPhysicalSendAfterProof(allowSelfNote: false),
                                  await validateInputResources?() ?? true,
                                  ownsPhysicalSendAfterProof(allowSelfNote: false) else { throw CancellationError() }
                        }
                        let proof = await linkExecutionRuntime?.agentSessionLinkProveProviderInput(for: session, claim: monitoring?.claim)
                        guard ownsPhysicalSendAfterProof(allowSelfNote: isSelfNote)
                        else { throw CancellationError() }
                        // Read proof can suspend after acquisition. Assert the same frozen switch
                        // evidence again at this final synchronous release fence, never re-fit it.
                        guard linkExecutionRuntime?.providerSwitchAcquirePhysicalDispatch(session: session, dispatchID: promptDispatchID)
                            ?? (session.pendingHandoff.providerSwitchDelivery == nil)
                        else { throw CancellationError() }
                        guard acquireFinalizedAgentSessionLinkDispatch() else { throw CancellationError() }
                        // A parked note remains unattempted throughout optional Read proof.
                        // Claim it before synchronous frontier consumption, with no intervening await.
                        if let noteDispatchID {
                            guard session.selfCompactNoteDispatchIsCurrent(noteDispatchID) else {
                                throw CancellationError()
                            }
                            var state = session.selfCompactState
                            guard state.noteWillAttempt(noteDispatchID) else {
                                throw CancellationError()
                            }
                            session.selfCompactState = state
                            persistenceRuntime?.scheduleSave(for: session)
                        }
                        let receipt: CodexTurnStartReceipt
                        do {
                            let released = proof.flatMap { linkExecutionRuntime?.agentSessionLinkHandoffProviderInput(for: session, dispatchID: promptDispatchID, claim: monitoring?.claim, proof: $0) }
                            guard released?.mustAbortDispatch != true else {
                                if let noteDispatchID {
                                    releaseParkedNoteBeforeDispatch(noteDispatchID)
                                }
                                throw CancellationError()
                            }
                            releasedMonitoringClaim = released?.claim
                            let baseText = isSelfNote ? text : released?.text(text) ?? monitoring?.text ?? text
                            let dispatchText = parkedNote.map { $0.frame + "\n\n" + baseText } ?? baseText
                            oracleAwareness = isSelfNote ? nil : session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
                            attemptedPhysicalSend = true
                            receipt = try await controller.startUserTurnWithPreparedPermissions(
                                text: oracleAwareness?.decorating(dispatchText) ?? dispatchText,
                                attachments: attachments,
                                model: physicalSelection.model,
                                reasoningEffort: physicalSelection.reasoningEffort,
                                serviceTier: physicalSelection.serviceTier, isolation: #isolation
                            ) {
                                guard !isSelfNote else { return nil }
                                guard ownsPhysicalSendAfterProof(allowSelfNote: false), let linkExecutionRuntime else { throw CancellationError() }
                                let baseline = try AgentSessionProviderInputRuntime.codexStartRetryText(
                                    text, session: session, dispatchID: promptDispatchID, links: linkExecutionRuntime,
                                    claim: &releasedMonitoringClaim, proof: proof, disclosedLocalInputs: released?.disclosedLocalInputs == true
                                )
                                let retry = parkedNote.map { $0.frame + "\n\n" + baseline } ?? baseline
                                return oracleAwareness?.decorating(retry) ?? retry
                            }
                            session.oracleBackgroundAwareness.accept(oracleAwareness)
                        } catch {
                            if let noteDispatchID {
                                var state = session.selfCompactState
                                _ = state.noteTransportFailed(noteDispatchID)
                                session.selfCompactState = state
                                persistenceRuntime?.scheduleSave(for: session)
                            }
                            throw error
                        }
                        if let noteDispatchID {
                            var state = session.selfCompactState
                            if state.noteAccepted(noteDispatchID) {
                                session.appendItem(AgentChatItem.selfCompactionNoteRestored(sequenceIndex: session.nextSequenceIndex))
                                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                            }
                            session.selfCompactState = state
                            persistenceRuntime?.scheduleSave(for: session)
                        }
                        if let auditTurnID {
                            session.updateAutomationAudit(turnID: auditTurnID) {
                                $0.recordCodexStartAccepted(
                                    effortRaw: physicalSelection.reasoningEffort,
                                    autoEffortApplied: physicalSelection.isAuto
                                )
                            }
                            persistenceRuntime?.scheduleSave(for: session)
                        }
                        return receipt
                    }
                    dispatched = true
                }
            case let .steer(identity):
                if let rejection = await prepareAgentSessionLinkPhysicalDispatch() {
                    return rejection
                }
                guard await computerUsePhysicalDispatchIsCurrent() else {
                    return .preDispatchRejected(message: CodexComputerUseWorkflow.ineligibleMessage)
                }
                let parkedNote = parkedNoteForCurrentBinding()
                logCodex("[AgentModeVM] sendCodexNativeMessage: calling controller.steerUserTurn expectedTurnID=\(identity.turnID)")
                if let auditTurnID {
                    session.updateAutomationAudit(turnID: auditTurnID) { $0.recordCodexDispatch(.steer) }
                    persistenceRuntime?.scheduleSave(for: session)
                }
                func recordAcceptedSteer() {
                    // A returned receipt consumes the message even if lifecycle reconciliation lags.
                    acceptMonitoring()
                    guard let auditTurnID else { return }
                    session.updateAutomationAudit(turnID: auditTurnID) { $0.recordCodexSteerAccepted() }
                    persistenceRuntime?.scheduleSave(for: session)
                }
                var steerProof: AgentSessionLinkProviderInputRelease.Proof?
                do {
                    preparedSteerAuthRetryTurn = session.codexPendingAuthRetryTurn
                    guard await providerLaunchInput?.validate(for: session) ?? true,
                          ownsPhysicalSendAfterProof(allowSelfNote: false),
                          await validateInputResources?() ?? true,
                          ownsPhysicalSendAfterProof(allowSelfNote: false) else { throw CancellationError() }
                    let proof = await linkExecutionRuntime?.agentSessionLinkProveProviderInput(for: session, claim: monitoring?.claim)
                    steerProof = proof
                    guard ownsPhysicalSendAfterProof(allowSelfNote: false)
                    else { throw CancellationError() }
                    guard acquireFinalizedAgentSessionLinkDispatch() else { throw CancellationError() }
                    if let parkedNote {
                        guard session.selfCompactNoteDispatchIsCurrent(parkedNote.dispatchID) else {
                            return .cancelled
                        }
                        var state = session.selfCompactState
                        guard state.noteWillAttempt(parkedNote.dispatchID) else { return .cancelled }
                        session.selfCompactState = state
                        persistenceRuntime?.scheduleSave(for: session)
                    }
                    let released = proof.flatMap { linkExecutionRuntime?.agentSessionLinkHandoffProviderInput(for: session, dispatchID: promptDispatchID, claim: monitoring?.claim, proof: $0) }
                    guard released?.mustAbortDispatch != true else {
                        if let parkedNote {
                            releaseParkedNoteBeforeDispatch(parkedNote.dispatchID)
                        }
                        throw CancellationError()
                    }
                    releasedMonitoringClaim = released?.claim
                    let baseText = released?.text(text) ?? monitoring?.text ?? text
                    let dispatchText = parkedNote.map { $0.frame + "\n\n" + baseText } ?? baseText
                    oracleAwareness = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
                    attemptedPhysicalSend = true
                    let receipt = try await controller.steerUserTurn(
                        text: oracleAwareness?.decorating(dispatchText) ?? dispatchText,
                        attachments: attachments,
                        expectedTurnID: identity.turnID
                    )
                    session.oracleBackgroundAwareness.accept(oracleAwareness)
                    if let parkedNote {
                        var state = session.selfCompactState
                        if state.noteAccepted(parkedNote.dispatchID) {
                            session.appendItem(AgentChatItem.selfCompactionNoteRestored(sequenceIndex: session.nextSequenceIndex))
                            presentationRuntime.requestUIRefresh(for: session, urgent: true)
                        }
                        session.selfCompactState = state
                        persistenceRuntime?.scheduleSave(for: session)
                    }
                    recordAcceptedSteer()
                    if receipt.acceptedTurnID != identity.turnID {
                        await reconcileAcceptedCodexSteerMismatch(
                            from: identity,
                            acceptedTurnID: receipt.acceptedTurnID,
                            controller: controller,
                            session: session
                        )
                    }
                } catch let mismatch as CodexTurnSteerError {
                    guard writerReceipt.disposition(for: session) != .claimLost else { throw mismatch }
                    session.oracleBackgroundAwareness.release(oracleAwareness)
                    oracleAwareness = nil
                    if let parkedNote {
                        // A definitive rejection re-parks the note; the ordinary fallback below then
                        // carries it exactly once on its own start. An ambiguous one settles instead
                        // of leaving the one-shot marker claimed forever.
                        var state = session.selfCompactState
                        if mismatch.definitivelyRejectsInput {
                            _ = state.noteDefinitivelyNotAttempted(parkedNote.dispatchID)
                        } else {
                            _ = state.noteTransportFailed(parkedNote.dispatchID)
                        }
                        session.selfCompactState = state
                        persistenceRuntime?.scheduleSave(for: session)
                        throw mismatch
                    }
                    guard requiredSteerTurn == nil,
                          case let .expectedTurnMismatch(expectedTurnID, actualTurnID, _) = mismatch,
                          let actualTurnID = actualTurnID?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !actualTurnID.isEmpty,
                          session.codexAuthoritativeActiveTurn == identity,
                          authoritativeCodexTurnIsCurrent(identity, session: session),
                          session.codexController.map(ObjectIdentifier.init) == ObjectIdentifier(controller)
                    else { throw mismatch }

                    /// The first RPC was refused. The same logical input still needs authority for a second write.
                    func ownsRetry() -> Bool {
                        session.activeRunOwnership == ownership && session.codexAuthoritativeActiveTurn == identity
                            && authoritativeCodexTurnIsCurrent(identity, session: session)
                            && ownsPhysicalSendAfterProof(allowSelfNote: false)
                    }
                    func refuseRetry() -> CancellationError {
                        if writerReceipt.disposition(for: session) == .current, session.activeRunOwnership == ownership {
                            attemptedPhysicalSend = false
                            // The canonical composer restores only proven non-delivery. An ordinary
                            // cancellation, including one after a possible write, cannot prove that.
                            if fallbackContext?.origin == .manual {
                                unattemptedSteerOutcome = .preDispatchRejected(message: "Codex send was cancelled before provider dispatch.")
                            }
                        }
                        return CancellationError()
                    }
                    guard ownsRetry(),
                          await providerLaunchInput?.validate(for: session) ?? true,
                          ownsRetry(), await validateInputResources?() ?? true,
                          ownsRetry(), await computerUsePhysicalDispatchIsCurrent(), ownsRetry() else { throw refuseRetry() }
                    if let claim = releasedMonitoringClaim, claim.requiresProviderInputProof {
                        guard let linkExecutionRuntime else { throw refuseRetry() }
                        do {
                            releasedMonitoringClaim = try linkExecutionRuntime.agentSessionLinkRetryPendingBaseline(
                                for: session, dispatchID: promptDispatchID, claim: claim, proof: steerProof
                            )
                        } catch {
                            throw refuseRetry()
                        }
                    }
                    guard ownsRetry() else { throw refuseRetry() }
                    logCodex(
                        "[AgentModeVM] sendCodexNativeMessage: retrying turn/steer once expected=\(expectedTurnID) actual=\(actualTurnID)"
                    )
                    let reconciliation = AgentTabSession.CodexPendingSteerLifecycleReconciliation(
                        priorIdentity: identity,
                        acceptedDispatchTurnID: actualTurnID
                    )
                    session.codexPendingSteerLifecycleReconciliation = reconciliation
                    let releaseReservation = attachmentRuntime?.protectSteerReservation(attachmentReservationID)
                    defer { releaseReservation?() }
                    do {
                        // This logical input already crossed handoff. A bounded transport retry
                        // reuses only its exact baseline; optional inputs never replay.
                        let retryText = AgentSessionProviderInputRuntime.codexRetryText(text, claim: releasedMonitoringClaim, session: session, dispatchID: promptDispatchID, links: linkExecutionRuntime)
                        oracleAwareness = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
                        let receipt = try await controller.steerUserTurn(
                            text: oracleAwareness?.decorating(retryText) ?? retryText,
                            attachments: attachments,
                            expectedTurnID: actualTurnID
                        )
                        session.oracleBackgroundAwareness.accept(oracleAwareness)
                        func ownsRetrySettlement() -> Bool {
                            writerReceipt.disposition(for: session) != .claimLost && session.activeRunOwnership == ownership
                                && authoritativeCodexTurnIsCurrent(identity, session: session)
                        }
                        if ownsRetrySettlement() { recordAcceptedSteer() }
                        /// A receipt proves delivery even when lifecycle preparation is unavailable.
                        func ownsReconciliation(_ current: AgentTabSession.CodexAuthoritativeTurnIdentity) -> Bool {
                            if current == identity {
                                return session.codexPendingSteerLifecycleReconciliation == reconciliation
                            }
                            return current.turnID == actualTurnID && session.codexPendingSteerLifecycleReconciliation == nil
                        }
                        if ownsRetrySettlement(),
                           let current = session.codexAuthoritativeActiveTurn, authoritativeCodexTurnIsCurrent(current, session: session),
                           ownsReconciliation(current)
                        {
                            // A start for the provisional target may have consumed the marker. The
                            // session follows that start, but the controller still tracks the original turn.
                            session.codexPendingSteerLifecycleReconciliation = current.turnID == receipt.acceptedTurnID ? nil : .init(
                                priorIdentity: current, acceptedDispatchTurnID: receipt.acceptedTurnID
                            )
                            if identity.turnID != receipt.acceptedTurnID {
                                _ = await controller.prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
                                    expectedCurrentTurnID: identity.turnID, acceptedDispatchTurnID: receipt.acceptedTurnID
                                )
                            }
                        }
                        // Either await can outlive the writer. Settle only the original receipts
                        // without publishing status, attachment or replay state to its successor.
                        guard ownsRetrySettlement() else {
                            linkExecutionRuntime?.acceptAgentSessionLinkReceipt(releasedMonitoringClaim)
                            if case let .mcp(attemptID) = fallbackContext?.origin {
                                session.codexSteerAckTracker.resolve(attemptID: attemptID, state: .steerAccepted)
                            }
                            return .sent
                        }
                    } catch {
                        guard writerReceipt.disposition(for: session) != .claimLost else { throw error }
                        if session.codexPendingSteerLifecycleReconciliation == reconciliation {
                            session.codexPendingSteerLifecycleReconciliation = nil
                        }
                        // Only a typed refusal of this write can authorize fallback. Even cancellation
                        // after dispatch can leave the provider holding the input.
                        unconfirmedSteerRetry = !(error is CodexTurnSteerError)
                        throw error
                    }
                } catch {
                    guard writerReceipt.disposition(for: session) != .claimLost else { throw error }
                    if let parkedNote {
                        var state = session.selfCompactState
                        _ = state.noteTransportFailed(parkedNote.dispatchID)
                        session.selfCompactState = state
                        persistenceRuntime?.scheduleSave(for: session)
                    }
                    throw error
                }
            case .fallback:
                preconditionFailure("Fallback dispatch plans return before provider dispatch")
            }
            // Steers settle at the receipt, before any lifecycle reconciliation can suspend.
            if case .start = dispatchPlan { acceptMonitoring() }
            // Managed-auth recovery can still replay this exact turn after acceptance. Hand it the
            // acknowledged claim so the replay can re-attach the identical fragment instead of
            // shipping the bare stored text and silently dropping the revision forever.
            if ownsAuthRetryTurn(), let acceptedClaim = releasedMonitoringClaim,
               var pendingAuthTurn = session.codexPendingAuthRetryTurn
            {
                pendingAuthTurn.monitoringDispatchID = pendingAuthTurn.monitoringDispatchID
                    ?? acceptedClaim.dispatchID
                pendingAuthTurn.monitoringClaim = acceptedClaim.baselineOnly
                session.codexPendingAuthRetryTurn = pendingAuthTurn
            }
            func acknowledgeAcceptedDispatch() async {
                if case let .mcp(attemptID) = fallbackContext?.origin {
                    let state: CodexSteerAckTracker.TerminalState = switch dispatchPlan {
                    case .start:
                        .startAccepted
                    case .steer:
                        .steerAccepted
                    case .fallback:
                        preconditionFailure("Fallback dispatch plans return before provider dispatch")
                    }
                    session.codexSteerAckTracker.resolve(attemptID: attemptID, state: state)
                } else if fallbackContext?.origin == .manual,
                          session.mcpControlContext != nil
                {
                    await mcpRuntime?.signalMCPInstructionDelivered(for: session)
                }
            }
            guard session.runID == sendRunID,
                  session.runState.isActive,
                  let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, controller)
            else {
                await acknowledgeAcceptedDispatch()
                logCodex("[AgentModeVM] sendCodexNativeMessage: provider accepted typed dispatch after the local run/controller changed")
                return .sent
            }
            logCodex("[AgentModeVM] sendCodexNativeMessage: typed turn dispatch returned successfully")
            await applySuccessfulCodexNativeSend(
                for: session,
                runID: sendRunID,
                attachments: attachments,
                attachmentReservationID: attachmentReservationID
            )
            await acknowledgeAcceptedDispatch()
            return .sent
        } catch let steerError as CodexTurnSteerError {
            guard writerReceipt.disposition(for: session) != .claimLost else {
                return .stale(reason: "The originating Codex writer changed before steer rejection settlement.")
            }
            if acquiredAgentSessionLinkPhysicalDispatch {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchFailure(
                    for: session,
                    dispatchID: promptDispatchID
                )
            }
            guard Self.capturedSendIsCurrent(
                session: session,
                sendRunID: sendRunID,
                sendRunAttemptID: sendRunAttemptIDAtEntry,
                controller: controller
            ) else {
                return .stale(reason: "Codex ignored a late steer rejection because the active run/controller changed.")
            }
            session.codexPendingTurnKind = nil
            let decision: CodexTurnFallbackDecision = switch steerError {
            case let .noActiveTurn(failure):
                .noActiveTurn(failure: failure)
            case let .expectedTurnMismatch(expectedTurnID, actualTurnID, failure):
                .expectedTurnMismatch(
                    expectedTurnID: expectedTurnID,
                    actualTurnID: actualTurnID,
                    failure: failure
                )
            case let .activeTurnNotSteerable(turnKind, failure):
                .activeTurnNotSteerable(turnKind: turnKind, failure: failure)
            }
            clearSubmittedAuthTurn()
            if isSelfNote {
                return .preDispatchRejected(message: "Codex did not queue the continuation note.")
            }
            return enqueueCodexFallback(
                session: session,
                context: fallbackContext,
                text: text,
                attachments: attachments,
                selection: selection,
                autoEffortApplied: initialSelection.isAuto,
                attachmentReservationID: attachmentReservationID,
                reason: decision,
                controller: controller,
                stopFence: effectiveStopFence,
                launchFence: providerLaunchInput?.dispatchFence
            )
        } catch {
            // A final input proof can suspend after this send's preparation. The same object,
            // binding, run and controller may now belong to a successor writer. No originating
            // cleanup (or auth recovery) may mutate that claim, even when no write was attempted.
            // This includes wake-ledger settlement: it reads the session's current pending wake,
            // not a receipt of this send's acquisition. Ordinary managed input has no wake to settle.
            guard writerReceipt.disposition(for: session) != .claimLost else {
                return .stale(reason: "The originating Codex writer changed before send settlement.")
            }
            if acquiredAgentSessionLinkPhysicalDispatch {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchFailure(
                    for: session,
                    dispatchID: promptDispatchID
                )
            }
            if let failedStartOwner, let completion = earlyCompletionsByDispatchOwner[failedStartOwner],
               !(error is CancellationError), !Task.isCancelled, effectiveStopFence.permitsStart(of: session),
               writerReceipt.disposition(for: session) == .current, session.activeRunOwnership == ownership,
               session.codexAuthoritativeActiveTurn == nil, session.codexAnonymousActiveTurn == nil,
               authoritativeCodexTurnIsCurrent(completion.turn, session: session),
               session.codexFallbackQueue.first == completion.head
            {
                // Keep the receipt ambiguous. Let the correlated event publish before the
                // runner can release this attempt, without retrying the original write.
                await withCheckedContinuation { completion.sender = $0 }
                return .failed(message: "Codex native send failed: \(error.localizedDescription)")
            }
            if !unconfirmedSteerRetry, error is CancellationError {
                guard Self.capturedSendIsCurrent(
                    session: session,
                    sendRunID: sendRunID,
                    sendRunAttemptID: sendRunAttemptIDAtEntry,
                    controller: controller
                ) else {
                    attachmentRuntime?.finalizeAttachmentsForTurn(
                        for: session,
                        reservationID: attachmentReservationID,
                        disposition: .restoreToPending
                    )
                    return .stale(reason: "Codex ignored a late send cancellation because the active run/controller changed.")
                }
                if case .steer = dispatchPlan, !attemptedPhysicalSend {
                    if ownsAuthRetryTurn(), session.codexPendingAuthRetryTurn == preparedSteerAuthRetryTurn {
                        session.codexPendingAuthRetryTurn = priorAuthRetryTurn
                    }
                    // Cancelling optional input preparation is not a terminal event for the
                    // provider turn already running. Keep it available for a later steer.
                    attachmentRuntime?.finalizeAttachmentsForTurn(
                        for: session, reservationID: attachmentReservationID, disposition: .restoreToPending
                    )
                    return unattemptedSteerOutcome
                }
                session.codexPendingTurnKind = nil
                clearSubmittedAuthTurn()
                if terminalizeRejectedSend {
                    await finalizeCodexRun(
                        session,
                        turnStatus: .interrupted,
                        reason: "send-cancelled",
                        notifyOnCompleted: false
                    )
                } else {
                    attachmentRuntime?.finalizeAttachmentsForTurn(
                        for: session,
                        reservationID: attachmentReservationID,
                        disposition: .restoreToPending
                    )
                    setRunningStatus(nil, source: nil, session: session)
                    presentationRuntime.requestUIRefresh(for: session, urgent: true)
                }
                return .cancelled
            }
            guard Self.capturedSendIsCurrent(
                session: session,
                sendRunID: sendRunID,
                sendRunAttemptID: sendRunAttemptIDAtEntry,
                controller: controller
            ) else {
                logCodex("[AgentModeVM] sendCodexNativeMessage: ignoring late send error for stale controller - \(error.localizedDescription)")
                return .stale(reason: "Codex ignored a late send failure because the active run/controller changed.")
            }
            session.codexPendingTurnKind = nil
            logCodex("[AgentModeVM] sendCodexNativeMessage: error - \(error)")
            if ownsAuthRetryTurn(), !unconfirmedSteerRetry, await attemptManagedCodexAuthRecovery(
                for: session,
                issue: nil,
                message: error.localizedDescription,
                sourceController: controller
            ) {
                return session.runState.isActive
                    ? .sent
                    : .failed(message: "Codex native send failed after managed authentication recovery.")
            }
            markCodexReconnectNeeded(for: session, source: "send-error")
            clearCodexAuthRecoveryAttempt(for: session.runID)
            clearSubmittedAuthTurn()
            let message = "Codex native send failed: \(error.localizedDescription)"
            await finalizeRejectedSend(message: message, reason: "send-error")
            return .failed(message: message)
        }
    }
}
