import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentSessionLinkExecutionRuntime {
    func inputRouting(for session: AgentTabSession, hasImages: Bool) -> AgentSessionInputRouting {
        .init(
            provider: session.selectedAgent, state: session.runState,
            hasContinuation: session.instructionContinuation != nil, hasImages: hasImages,
            hasApproval: session.pendingApproval != nil,
            acpPromptAvailable: session.pendingAskUser == nil
                && session.pendingUserInputRequest == nil && session.pendingPermissionsRequest == nil
                && session.runID != nil && session.activeRunAttemptID != nil && session.acpController != nil
        )
    }

    /// Managed input deliberately has no draft, attachment, interview or local workflow access.
    func agentSessionLinkManagedSteerRoute(for session: AgentTabSession) -> AgentSessionLinkManagedSteerRoute? {
        inputRouting(for: session, hasImages: false).managedSteering
    }

    func submitActiveProviderSteering(
        _ route: AgentSessionInputRouting.ActiveSteeringRoute,
        session: TabSession,
        wrappedText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        trimmedText: String,
        userItem: AgentChatItem,
        managedTurn: AgentNoncomposerTurn? = nil,
        localComposerCandidate: UUID? = nil,
        skipsSlashExpansion: Bool = false,
        providerTaggedFiles: [AgentTaggedFileAttachment]? = nil,
        originatingCommand: AgentSessionRuntimeStore.Command? = nil
    ) -> Bool {
        guard let owner = scope, owner.sessions[session.tabID] === session,
              let service = owner.execution else { return false }
        if let originatingCommand,
           originatingCommand.writer.scope !== owner || originatingCommand.writer.session !== session || !originatingCommand.isCurrent
        {
            return false
        }
        // Steering recovery restores a queued instruction's draft into the composer. A managed
        // steer carries none, so a withdrawn one can never reappear as the target user's draft.
        let restorableDraftText = managedTurn == nil ? trimmedText : ""
        let inputAdmission: AgentProviderInputAdmission? = originatingCommand.flatMap(AgentSessionRuntimeStore.WriterReceipt.init).map { writer in
            .init(isCurrent: { [weak session] in
                guard let session else { return false }
                return writer.disposition(for: session) == .current
            }, ownsCleanup: { [weak session] in
                guard let session else { return false }
                return writer.disposition(for: session) != .claimLost
            })
        }
        switch route {
        case .acpPrompt:
            // ACP live steering uses the same serialized queued-flush shape as
            // Claude native steering. The run service waits for MCP tools to go idle,
            // sends session/cancel, waits for the active ACP prompt to settle, then
            // submits the steering session/prompt. Do not prompt directly here.
            let interruptedPromptProviderText = Self.interruptedACPProviderText(for: session, before: userItem)
            let steering = TabSession.ACPSteeringInstruction(
                id: UUID(),
                targetRunID: session.runID,
                targetRunAttemptID: session.activeRunAttemptID,
                providerText: wrappedText,
                interruptedPromptProviderText: interruptedPromptProviderText,
                attachments: attachmentsToSend,
                taggedFileAttachments: taggedFilesToSend,
                draftText: restorableDraftText,
                optimisticUserItemID: userItem.id,
                createdAt: Date(),
                managed: managedTurn.map {
                    TabSession.ACPSteeringManagedContext(
                        sink: $0.sink,
                        attributedItemID: userItem.id,
                        endpoint: $0.endpoint,
                        attribution: $0.attribution
                    )
                },
                skipsSlashExpansion: skipsSlashExpansion,
                providerTaggedFileAttachments: providerTaggedFiles,
                runtimeInputAdmission: inputAdmission
            )
            let command = originatingCommand ?? instructionCommand(for: session)
            #if DEBUG
                let steeringAdmitted: @MainActor () -> Bool = { command?.isCurrent ?? (owner.executableHost?.workspaceActivation == nil) }
            #else
                let steeringAdmitted: @MainActor () -> Bool = { command?.isCurrent == true }
            #endif
            return enqueueACPSteering(
                steering, session: session, owner: owner, service: service, localComposerCandidate: localComposerCandidate,
                admitted: steeringAdmitted
            )
        case .claudeNativeInterrupt:
            return owner.startup.queueClaudeSteering(
                session: session, service: service, wrappedText: wrappedText,
                attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                draftText: restorableDraftText, userItem: userItem,
                localComposerCandidate: localComposerCandidate, skipsSlashExpansion: skipsSlashExpansion,
                providerTaggedFiles: providerTaggedFiles,
                accepted: { managedTurn?.sink.resolve(.delivered(.queuedInterrupt)) },
                inputAdmission: inputAdmission
            )
        }
    }

    @discardableResult
    func submitNoncomposerSteer(
        tabID: UUID, session: TabSession, displayText: String, turn: AgentNoncomposerTurn,
        route: AgentSessionLinkManagedSteerRoute, workflow: AgentWorkflowDefinition? = nil,
        environment: ManagedInputEnvironment,
        originatingCommand: AgentSessionRuntimeStore.Command? = nil
    ) -> Bool {
        guard let owner = scope, let command = originatingCommand ?? admit(endpoint: turn.endpoint),
              command.isCurrent, command.writer.scope === owner,
              owner.sessions[tabID] === session, command.writer.session === session,
              environment.workspaceID == command.identity.workspaceID,
              environment.resourcesAreCurrent(), commands.workspaceID(session) == environment.workspaceID,
              session.operationAdmissionFailureMessage == nil,
              agentSessionLinkManagedSteerRoute(for: session) == route,
              (route != .claudeInterrupt && route != .acpQueued) || owner.execution != nil else { return false }
        guard admitsWorkflow(workflow, for: session), let receipt = AgentSessionRuntimeStore.WriterReceipt(command) else { return false }
        let resourcesAreCurrent = environment.resourcesAreCurrent
        let inputAdmission = AgentSessionProviderInputRuntime.Admission(isCurrent: { [weak session] in
            guard let session else { return false }
            return receipt.disposition(for: session) == .current && resourcesAreCurrent()
        }, ownsCleanup: { [weak session] in
            guard let session else { return false }
            return receipt.disposition(for: session) != .claimLost
        }, externalInputFence: environment.externalInputFence)
        let wrapped = workflow?.wrapUserText(
            session.isCodexComputerUseArmed
                ? CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: turn.providerText) : turn.providerText,
            housekeeping: (owner.executableHost?.effectiveWorkflowRouteToolSupport ?? .unrestricted).workflowHousekeeping(enabled: environment.settings.showBuiltInWorkflowCleanupGuidance())
        ) ?? (
            session.isCodexComputerUseArmed
                ? CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: turn.providerText) : turn.providerText
        )
        if session.runState != .waitingForUser { owner.stream.flushPendingAssistantDelta(session) }
        cancelSelfCompactForAcceptedInput(session)
        session.noteAcceptedTaskInput()
        let row = AgentChatItem.user(
            displayText, sequenceIndex: session.nextSequenceIndex, workflow: workflow,
            crossSessionAttribution: turn.attribution, externalInputMetadata: turn.externalInputMetadata,
            dispatchedProviderText: wrapped
        )
        let rollback = owner.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: row)
        session.appendItem(row)
        turn.sink.noteAppended(itemID: row.id)
        let router = environment.settings.modelRouterConfiguration().enabled
        let effort = environment.settings.autoEffortEnabled()
        session.appendAutomationAudit(.init(
            turnID: row.id, createdAt: row.timestamp,
            router: .init(configured: router, eligible: false, judgmentRequested: false, decision: router ? .ineligible : .disabled),
            autoEffort: .init(configured: effort, eligible: false, judgmentRequested: false, decision: effort ? .ineligible : .disabled),
            acceptedProviderRaw: session.selectedAgent.rawValue, acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: session.selectedReasoningEffortRaw
        ))
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        cancelAgentSessionLinkAutoWake(for: turn.endpoint, reason: .localUserWon)
        owner.presentation.bindingChanged(session)
        owner.persistence.scheduleSave(for: session)
        // Wait results are provider-facing, not transcript display text.
        wakeInputWaiters(session: session, message: turn.externalInputMetadata == nil ? displayText : turn.providerText, environment: environment, isManaged: true)

        if session.selectedAgent != .codexExec {
            let preview = AgentSessionProviderInputRuntime.renderProviderMessage(text: wrapped, attachments: [], agent: session.selectedAgent)
            _ = owner.usage.nonCodexContextUsageEstimator(for: session.selectedAgent)?
                .enqueueUserTurnEstimate(messageForProvider: preview, session: session)
            if route == .waitingInstruction { _ = owner.usage.dequeuePendingNonCodexUserTokens(for: session) }
        }
        switch route {
        case .waitingInstruction:
            dispatchManagedWaitingInstruction(
                command: command,
                session: session,
                text: wrapped,
                row: row,
                rollback: rollback,
                turn: turn,
                environment: environment
            )
        case .codex:
            dispatchManagedCodex(
                command: command,
                session: session,
                text: wrapped,
                row: row,
                rollback: rollback,
                turn: turn,
                environment: environment
            )
        case .claudeInterrupt:
            guard let service = owner.execution else { preconditionFailure("Admission requires an execution service") }
            if !owner.startup.queueClaudeSteering(
                session: session, service: service, wrappedText: wrapped, attachments: [], taggedFiles: [],
                draftText: "", userItem: row, localComposerCandidate: nil, skipsSlashExpansion: false,
                accepted: { turn.sink.resolve(.delivered(.queuedInterrupt)) },
                inputAdmission: inputAdmission
            ) { withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn) }
        case .acpQueued:
            guard let service = owner.execution else { preconditionFailure("Admission requires an execution service") }
            let steering = TabSession.ACPSteeringInstruction(
                id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
                providerText: wrapped, interruptedPromptProviderText: Self.interruptedACPProviderText(for: session, before: row),
                attachments: [], taggedFileAttachments: [], draftText: "", optimisticUserItemID: row.id,
                createdAt: Date(), managed: .init(
                    sink: turn.sink,
                    attributedItemID: row.id,
                    endpoint: turn.endpoint,
                    attribution: turn.attribution
                ),
                runtimeInputAdmission: inputAdmission
            )
            if !enqueueACPSteering(
                steering, session: session, owner: owner, service: service,
                admitted: { command.isCurrent && environment.resourcesAreCurrent() }
            ) {
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
            }
        }
        return true
    }

    @discardableResult
    func enqueueACPSteering(
        _ instruction: TabSession.ACPSteeringInstruction, session: TabSession, owner: AgentSessionRuntimeStore.Scope,
        service: AgentModeRunService, localComposerCandidate: UUID? = nil,
        admitted: @escaping @MainActor () -> Bool
    ) -> Bool {
        guard scope === owner, owner.execution === service,
              let membership = owner.membership(of: session), admitted() else { return false }
        session.pendingACPSteeringInstructions.append(instruction)
        session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
        guard !session.isMCPInstructionDispatchInProgress else { return true }
        let stopFence = AgentRunStartStopFence(session: session)
        owner.retainMessageEffect(for: session) {
            guard membership.isCurrent, stopFence.permitsStart(of: session) else { return }
            guard admitted() else {
                service.withdrawQueuedManagedACPSteering(id: instruction.id, session: session, stopFence: stopFence)
                return
            }
            let accepted = await service.submitQueuedACPSteeringIfSupported(session: session)
            guard membership.isCurrent, stopFence.permitsStart(of: session), !accepted else { return }
            service.settleRejectedACPSteeringSubmission(id: instruction.id, session: session, stopFence: stopFence)
        }
        return true
    }

    private func cancelSelfCompactForAcceptedInput(_ session: TabSession) {
        guard session.selfCompactState.active != nil else { return }
        if let phase = session.selfCompactState.active?.phase,
           phase == .scheduled || phase == .compactDispatchPending
        {
            session.selfCompactState.settle(.cancelled, noteDelivery: .notSent, completionVerified: false)
            session.appendItem(.selfCompactionCancelled(sequenceIndex: session.nextSequenceIndex))
        }
        session.selfCompactNativeCompletion?.supersedeForOrdinaryInput()
    }

    static func interruptedACPProviderText(for session: TabSession, before row: AgentChatItem) -> String? {
        guard let prior = session.items.last(where: { $0.kind == .user && $0.sequenceIndex < row.sequenceIndex }) else { return nil }
        if let dispatched = prior.dispatchedProviderText { return dispatched }
        guard !prior.hasNonLocalProvenance else { return nil }
        let text = AgentSessionProviderInputRuntime.renderProviderMessage(text: prior.text, attachments: prior.attachments, agent: session.selectedAgent)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func withdrawManagedInput(
        command: AgentSessionRuntimeStore.Command, session: TabSession, row: AgentChatItem,
        rollback: AgentTurnUserAnchorRollbackState, turn: AgentNoncomposerTurn
    ) {
        // Originating cleanup may proceed under suspension, but never on a successor binding.
        guard command.writer.ownsPersistentClaim else {
            turn.sink.resolve(.unconfirmed(message: "The originating writer changed before input settlement."))
            return
        }
        if let index = session.items.firstIndex(where: { $0.id == row.id }) { _ = session.removeItem(at: index) }
        command.writer.scope.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
        command.writer.scope.presentation.bindingChanged(session)
        command.writer.scope.persistence.scheduleSave(for: session)
        requestUIRefresh(tabID: session.tabID, urgent: true)
        turn.sink.resolve(.notAccepted(message: "The session changed before the steer reached the provider."))
    }

    private func dispatchManagedCodex(
        command: AgentSessionRuntimeStore.Command, session: TabSession, text: String, row: AgentChatItem,
        rollback: AgentTurnUserAnchorRollbackState, turn: AgentNoncomposerTurn, environment: ManagedInputEnvironment
    ) {
        let owner = command.writer.scope
        let attemptID = session.codexSteerAckTracker.beginAttempt()
        let ticket = session.codexDispatchSerialGate.issueTicket()
        let stopFence = AgentRunStartStopFence(session: session)
        let ownership = session.activeRunOwnership
        let controllerID = session.codexController.map(ObjectIdentifier.init)
        let receipt = AgentSessionRuntimeStore.WriterReceipt(command)
        session.codexSteerAckTracker.authorizeDispatch(attemptID: attemptID)
        owner.retainMessageEffect(for: session) { [self] in
            guard await session.codexSteerAckTracker.awaitDispatchAuthorization(attemptID: attemptID) else {
                session.codexDispatchSerialGate.cancel(ticket)
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
                return
            }
            guard await session.codexDispatchSerialGate.awaitTurn(ticket) else {
                session.codexSteerAckTracker.resolve(attemptID: attemptID, state: .cancelled)
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
                return
            }
            defer { session.codexDispatchSerialGate.finish(ticket) }
            var capturedWorkspace: AgentSessionProviderInputRuntime.WorkspaceSource?
            @MainActor func isCurrent() -> Bool {
                command.isCurrent && environment.resourcesAreCurrent() && (capturedWorkspace?.isCurrent() ?? true)
                    && stopFence.permitsStart(of: session)
                    && agentSessionLinkObserverEndpoint(tabID: session.tabID) == turn.endpoint
                    && session.runState.isActive && session.activeRunOwnership == ownership
                    && session.codexController.map(ObjectIdentifier.init) == controllerID
            }
            var failures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
            let augmented: String
            let providerLaunchInput: AgentProviderLaunchInput?
            do {
                augmented = try await commands.input.augmentUserMessage(
                    text, attachments: [], taggedFileAttachments: [], agent: session.selectedAgent,
                    workspacePaths: commands.workspacePaths(), workspace: {
                        let source = try await self.commands.inputWorkspace(session, command)
                        capturedWorkspace = source
                        return source
                    },
                    workspaceCaptureOrder: commands.workspaceCaptureOrder,
                    session: session, handoff: owner.handoff, ignoresPendingHandoff: false,
                    skipsSlashExpansion: false, isCurrent: isCurrent, onTaggedFileFailures: { failures = $0 }
                )
                try command.requireCurrent()
                guard isCurrent() else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                providerLaunchInput = try await environment.captureProviderLaunchInput(command)
            } catch {
                session.codexSteerAckTracker.resolve(attemptID: attemptID, state: .cancelled)
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
                return
            }
            guard isCurrent(), await environment.validateResources(command), isCurrent(),
                  await capturedWorkspace?.validate() ?? true, isCurrent()
            else {
                session.codexSteerAckTracker.resolve(attemptID: attemptID, state: .cancelled)
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
                return
            }
            let fallback = TabSession.CodexFallbackSubmissionContext(
                queueID: UUID(), providerText: augmented, attachments: [], taggedFileAttachments: [], draftText: "",
                optimisticUserItemID: row.id, origin: .mcp(attemptID: attemptID), dispatchTicket: ticket,
                stopFence: stopFence, isLocalUserInput: false, externalInputFence: environment.externalInputFence
            )
            var inputWasAttempted = false
            let outcome: CodexAgentModeCoordinator.NativeSendOutcome
            if isCurrent(), let receipt, let ownership, let coordinator = codexCoordinator {
                AgentSessionProviderInputRuntime.recordTaggedFileFailures(failures, session: session, scope: owner)
                outcome = await coordinator.sendCodexNativeMessage(
                    session: session, writerReceipt: receipt, ownership: ownership, text: augmented,
                    attachments: [], fallbackContext: fallback, stopFence: stopFence, terminalizeRejectedSend: false,
                    providerLaunchInput: providerLaunchInput,
                    // Carry the admitted command through native route/read-proof awaits. Resource
                    // currency alone can survive same-object writer claim reacquisition.
                    inputResourcesAreCurrent: isCurrent,
                    validateInputResources: {
                        guard isCurrent(), await capturedWorkspace?.validate() ?? true else { return false }
                        return isCurrent()
                    },
                    inputAttemptChanged: { inputWasAttempted = $0 }
                )
            } else { outcome = .preDispatchRejected(message: "The originating Codex writer or attempt changed before dispatch.") }
            if !outcome.didSend, !inputWasAttempted {
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
            } else { session.deferredActiveAgentRunTimerRollback = nil }
            let state: CodexSteerAckTracker.TerminalState = switch outcome {
            case .sent: .steerAccepted
            case let .queuedFallback(id, _): .durablyQueued(queueID: id)
            case let .preDispatchRejected(message), let .failed(message): .failed(message: message)
            case let .stale(reason): .stale(reason: reason)
            case .cancelled: .cancelled
            }
            session.codexSteerAckTracker.resolve(attemptID: attemptID, state: state)
            let terminal = await session.codexSteerAckTracker.awaitTerminalState(attemptID: attemptID)
            if inputWasAttempted, !outcome.didSend {
                turn.sink.resolve(.unconfirmed(message: "The Codex input was attempted, but its acceptance is unconfirmed. Read the session before retrying."))
            } else { turn.sink.resolve(Self.agentSessionLinkManagedSteerOutcome(for: terminal)) }
        }
    }

    static func agentSessionLinkManagedSteerOutcome(for state: CodexSteerAckTracker.TerminalState) -> AgentSessionLinkManagedSteerOutcome {
        switch state {
        case .steerAccepted, .controlAccepted: .delivered(.steered)
        case .startAccepted: .delivered(.runStarted)
        case .durablyQueued: .delivered(.queuedFollowUp)
        case let .failed(message): .notAccepted(message: message)
        case .cancelled: .notAccepted(message: "Codex cancelled the steer before it reached the session.")
        case let .stale(reason): .notAccepted(message: reason)
        case .timedOut: .unconfirmed(message: "Codex did not confirm the steer in time.")
        }
    }

    func enqueueCanonicalWaitingInstruction(
        command: AgentSessionRuntimeStore.Command, text: String, row: AgentChatItem,
        providerTaggedFiles: [AgentTaggedFileAttachment], stop: AgentRunStartStopFence,
        localComposerCandidate: UUID?, skipsSlashExpansion: Bool, receipt: AgentSessionMessageDelivery.Receipt
    ) {
        dispatchWaitingInstruction(
            command: command, text: text, attachments: row.attachments, taggedFiles: providerTaggedFiles,
            skipsSlashExpansion: skipsSlashExpansion, localComposerCandidate: localComposerCandidate,
            environment: commands.managedInputEnvironment(command.writer.session), stop: stop,
            rejectInput: { receipt.settle(.notDispatched($0)) },
            acceptInput: { receipt.settle(.accepted) }
        )
    }

    func dispatchLocalWaitingInstruction(
        session: TabSession, text: String, row: AgentChatItem, providerTaggedFiles: [AgentTaggedFileAttachment],
        rollback: AgentTurnUserAnchorRollbackState, draftText: String, workflow: AgentWorkflowDefinition?, workflowGeneration: UInt64?,
        localComposerCandidate: UUID?, skipsSlashExpansion: Bool, managedTurn: AgentNoncomposerTurn? = nil,
        rejectedPresentation: ((String) -> Void)? = nil
    ) {
        guard let owner = scope, let membership = owner.membership(of: session) else { return }
        let command = instructionCommand(for: session)
        let reject: (String) -> Void = { message in
            guard membership.isCurrent, command?.writer.ownsPersistentClaim ?? true else {
                managedTurn?.sink.resolve(.unconfirmed(message: message))
                return
            }
            if let index = session.items.firstIndex(where: { $0.id == row.id }) { _ = session.removeItem(at: index) }
            owner.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
            owner.presentation.requestUIRefresh(for: session, urgent: true)
            owner.persistence.scheduleSave(for: session)
            if let managedTurn {
                managedTurn.sink.resolve(.notAccepted(message: message))
                return
            }
            _ = owner.drafts.restoreRejectedSubmission(
                session: session, draftText: draftText, attachments: row.attachments,
                taggedFiles: row.taggedFileAttachments, workflow: workflow,
                workflowMutationGeneration: workflowGeneration, message: message
            )
            rejectedPresentation?(message)
        }
        guard let command else {
            reject("The originating session could not admit this reply.")
            return
        }
        dispatchWaitingInstruction(
            command: command, text: text, attachments: row.attachments, taggedFiles: providerTaggedFiles,
            skipsSlashExpansion: skipsSlashExpansion, localComposerCandidate: localComposerCandidate,
            environment: commands.managedInputEnvironment(session), rejectInput: reject,
            acceptInput: { managedTurn?.sink.resolve(.delivered(.deliveredToWaitingInstruction)) }
        )
    }

    private func dispatchManagedWaitingInstruction(
        command: AgentSessionRuntimeStore.Command, session: TabSession, text: String, row: AgentChatItem,
        rollback: AgentTurnUserAnchorRollbackState, turn: AgentNoncomposerTurn, environment: ManagedInputEnvironment
    ) {
        dispatchWaitingInstruction(
            command: command, text: text, environment: environment,
            rejectInput: { [self] _ in
                withdrawManagedInput(command: command, session: session, row: row, rollback: rollback, turn: turn)
            },
            acceptInput: { turn.sink.resolve(.delivered(.deliveredToWaitingInstruction)) }
        )
    }

    private func dispatchWaitingInstruction(
        command: AgentSessionRuntimeStore.Command, text: String, attachments: [AgentFileAttachment] = [],
        taggedFiles: [AgentTaggedFileAttachment] = [], skipsSlashExpansion: Bool = false,
        localComposerCandidate: UUID? = nil, environment: ManagedInputEnvironment?, stop: AgentRunStartStopFence? = nil,
        rejectInput: @escaping (String) -> Void, acceptInput: @escaping () -> Void
    ) {
        let owner = command.writer.scope
        let session = command.writer.session
        let ownership = session.activeRunOwnership
        let waitID = session.instructionWaitID
        let controllerID = session.codexController.map(ObjectIdentifier.init)
        let dispatchID = AgentSessionLinkPromptDispatchID.waitingContinuation(waitID: waitID ?? session.tabID)
        let ticket = session.codexDispatchSerialGate.issueTicket()
        owner.retainMessageEffect(for: session) { [self] in
            defer { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
            guard await session.codexDispatchSerialGate.awaitTurn(ticket) else {
                rejectInput("The input queue closed before delivering this reply.")
                return
            }
            defer { session.codexDispatchSerialGate.finish(ticket) }
            var capturedWorkspace: AgentSessionProviderInputRuntime.WorkspaceSource?
            @MainActor func isCurrent() -> Bool {
                guard let waitID else { return false }
                return command.isCurrent && (stop?.permitsStart(of: session) ?? true) && (environment?.resourcesAreCurrent() ?? true) && (capturedWorkspace?.isCurrent() ?? true)
                    && ownsInstructionWait(command: command, waitID: waitID)
                    && (
                        ownership.map { session.isCurrentRunAttemptForCurrentBinding($0) && session.quietLedger.isOpen(owner: $0) }
                            ?? (session.activeRunOwnership == nil)
                    )
                    && session.instructionContinuation != nil && session.instructionWaitID == waitID
                    && session.codexController.map(ObjectIdentifier.init) == controllerID
            }
            var ownsDispatchClaim = false
            @MainActor func reject(_ message: String = "The waiting request changed before the provider received this reply.") {
                if ownsDispatchClaim { agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID) }
                rejectInput(message)
            }
            guard isCurrent() else { reject()
                return
            }
            var failures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
            let augmented: String
            do {
                augmented = try await commands.input.augmentUserMessage(
                    text, attachments: attachments, taggedFileAttachments: taggedFiles, agent: session.selectedAgent,
                    workspacePaths: commands.workspacePaths(), workspace: {
                        let source = try await self.commands.inputWorkspace(session, command)
                        capturedWorkspace = source
                        return source
                    },
                    workspaceCaptureOrder: commands.workspaceCaptureOrder,
                    session: session, handoff: owner.handoff, ignoresPendingHandoff: false,
                    skipsSlashExpansion: skipsSlashExpansion, isCurrent: isCurrent, onTaggedFileFailures: { failures = $0 }
                )
            } catch {
                reject()
                return
            }
            guard isCurrent(), await (environment?.validateResources(command) ?? true), isCurrent(),
                  await capturedWorkspace?.validate() ?? true, isCurrent()
            else { reject()
                return
            }
            let readiness = await qualifyProviderInputRoute(for: session)
            guard readiness.allowsDispatch else {
                let message = switch readiness {
                case .unavailable: "RepoPrompt MCP route qualification was unavailable. Your instruction was restored."
                case .superseded: "RepoPrompt MCP route qualification changed before dispatch. Your instruction was restored."
                case .cancelled: "The instruction was cancelled before provider dispatch and was restored."
                case .notRequired, .ready: "The instruction was not sent and was restored."
                }
                reject(message)
                return
            }
            guard isCurrent() else { reject()
                return
            }
            guard agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: readiness) else {
                reject("RepoPrompt MCP routing changed before provider dispatch. Your instruction was restored.")
                return
            }
            let monitoring = agentSessionLinkDecoratedProviderText(augmented, session: session, dispatchID: dispatchID)
            ownsDispatchClaim = monitoring.claim != nil
            guard !monitoring.mustAbortDispatch else {
                reject("RepoPrompt MCP catalog input was unavailable. Your instruction was restored.")
                return
            }
            guard await capturedWorkspace?.validate() ?? true, isCurrent() else { reject()
                return
            }
            let proof = await agentSessionLinkProveProviderInput(for: session, claim: monitoring.claim)
            guard isCurrent(), !Task.isCancelled,
                  agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: readiness),
                  let waitID,
                  resumeWaitingInstructionContinuation(
                      command: command,
                      waitID: waitID,
                      providerText: monitoring.text,
                      claim: monitoring.claim,
                      origin: .user,
                      inputProof: proof,
                      undecoratedProviderText: augmented
                  )
            else { reject()
                return
            }
            AgentSessionProviderInputRuntime.recordTaggedFileFailures(failures, session: session, scope: owner)
            session.deferredActiveAgentRunTimerRollback = nil
            acceptInput()
        }
    }

    func wakeInputWaiters(
        session: TabSession, message: String?, environment: ManagedInputEnvironment, isManaged: Bool
    ) {
        guard session.runState == .running, !session.isMCPInstructionDispatchInProgress, let owner = scope else { return }
        let runID = session.runID
        let attemptID = session.activeRunAttemptID
        let currentOrigin: @MainActor () -> UUID? = { [weak session, weak owner] in
            guard let session, owner?.sessions[session.tabID] === session,
                  session.runState.isActive, session.runID == runID, session.activeRunAttemptID == attemptID else { return nil }
            return runID
        }
        if let runID,
           session.selectedAgent != .codexExec || codexCoordinator?.isCodexCompactionInFlight(session: session) == true
        {
            owner.retainMessageEffect(for: session) {
                await environment.tools.wakeAgentRunWaitersOwnedByActiveRun(
                    runID: runID, source: isManaged ? "managed-active-submit-parent-run" : "manual-active-submit-parent-run", steeringMessage: message,
                    steeringOriginRunID: currentOrigin,
                    publicationForSessionID: { id in owner.mcp.waitPublication(sessionID: id) }
                )
            }
        }
        if let (snapshot, context) = owner.mcp.currentSteeringSnapshot(for: session, operation: isManaged ? "managed steer" : "active composer input") {
            owner.retainMessageEffect(for: session) {
                guard owner.mcp.mcpControlContextMatches(
                    tabID: session.tabID,
                    sessionID: snapshot.sessionID,
                    activationID: context.activationID,
                    registration: context.registration
                ) else { return }
                await AgentRunSessionStore.wakeCurrentWaiters(
                    snapshot, cursor: .init(registration: context.registration, epoch: context.currentEpoch),
                    reason: .steeringRequested, steeringMessage: message, steeringOriginRunID: currentOrigin()
                )
            }
        }
    }
}
