import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentComposerSubmitAttempt {
    @MainActor
    func permitsDelivery(to session: AgentTabSession, links: AgentSessionLinkExecutionRuntime?, hasImages: Bool) -> Bool {
        guard requiresActiveSteering else { return true }
        guard let links else { return false }
        if session.selectedAgent == .codexExec {
            guard let turn = target.expectedCodexTurn, turn == session.codexAuthoritativeActiveTurn else { return false }
        }
        return permitsDelivery(
            runID: session.runID, runAttemptID: session.activeRunAttemptID,
            routing: links.inputRouting(for: session, hasImages: hasImages)
        )
    }
}

extension AgentSessionComposerSubmitRuntime {
    struct CanonicalInputRequest {
        let row: AgentChatItem
        let message: String
        let providerTaggedFiles: [AgentTaggedFileAttachment]
        let restorationDraftText: String
        let followUpDraftText: String
        let steeringDraftText: String
        let workflow: AgentWorkflowDefinition?
        let workflowMutationGeneration: UInt64?
        let autoEffortSelection: AutoEffortTurnSelection?
        let routerAudit: AgentAutomationTurnAudit.Feature?
        let autoEffortAudit: AgentAutomationTurnAudit.Feature?
        let repromptAudit: AgentAutomationTurnAudit.Reprompt?
        let steeringMessage: String?
        let skipsSlashExpansion: Bool
        let registersLocalComposerOrigin: Bool
        let consumesPreparedAttachments: Bool
        let stopFence: AgentRunStartStopFence?
        let providerSwitchPreparation: AgentProviderSwitchSendPreparation?
    }

    typealias CanonicalInputAdmission = AgentSessionMessageDelivery.Admission

    /// An immutable submitted payload, not an admission or a second submission ledger.
    struct PreparedTurn {
        let publication: CanonicalPublication
        let message: String
        let attachments: [AgentFileAttachment]
        let taggedFiles: [AgentTaggedFileAttachment]
        let providerTaggedFiles: [AgentTaggedFileAttachment]
        let userItemID: UUID
        let draftText: String
        let workflow: AgentWorkflowDefinition?
        let workflowMutationGeneration: UInt64?
        let anchorRollback: AgentTurnUserAnchorRollbackState
        let autoEffortSelection: AutoEffortTurnSelection?
        let options: AgentDirectRunStartOptions
        let providerSwitchPreparation: AgentProviderSwitchSendPreparation?

        var rollbackPayload: CanonicalRollbackPayload {
            CanonicalRollbackPayload(
                publication: publication,
                draftText: draftText,
                workflow: workflow,
                workflowMutationGeneration: workflowMutationGeneration,
                anchorRollback: anchorRollback,
                localComposerCandidate: options.localComposerCandidate,
                isCodexProviderSwitchHandover: providerSwitchPreparation?.agent == .codexExec
            )
        }
    }

    /// The claim is checked at the point the exact writer takes the input. The retained
    /// producer then uses only that writer, the Stop fence and its immutable provider payload.
    func acceptCanonicalInput(
        _ request: CanonicalInputRequest, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        rejectedPresentation: ((String) -> Void)? = nil,
        afterAttachmentRestartStop: (@MainActor () async -> Void)? = nil,
        attachmentRestartFinished: (@MainActor () -> Void)? = nil
    ) -> CanonicalInputAdmission {
        let owner = claim.scope
        let stale = Self.staleTargetMessage
        guard let links = owner.linkExecution else { return .refused(stale) }
        var acceptedHandover: AgentProviderSwitchSendPreparation?
        return acceptCanonicalInputCore(
            row: request.row,
            claim: claim,
            stopFence: request.stopFence,
            registersLocalComposerOrigin: request.registersLocalComposerOrigin,
            consumesPreparedAttachments: request.consumesPreparedAttachments,
            restorationDraftText: request.restorationDraftText,
            workflow: request.workflow,
            workflowMutationGeneration: request.workflowMutationGeneration,
            isCodexProviderSwitchHandover: request.providerSwitchPreparation?.agent == .codexExec,
            hostIsCurrent: { host.scope === owner && owner.executableHost === host && host.workspaceActivation?.isCurrent == true },
            validatePrePublish: { session in
                if let preparation = request.providerSwitchPreparation,
                   !links.providerSwitchPreparationIsCurrent(preparation, session: session)
                {
                    return AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
                }
                return nil
            },
            beforePublish: { session in
                if session.runState.isActive, session.runState != .waitingForUser {
                    owner.stream.flushPendingAssistantDelta(session)
                }
                links.agentSelfCompactCancelForAcceptedLocalInput(session)
                acceptedHandover = request.providerSwitchPreparation?.accepting(request.row.id, session: session)
            },
            makePayload: { accepted, stop in
                let row = accepted.publication.item
                return PreparedTurn(
                    publication: accepted.publication, message: request.message, attachments: row.attachments,
                    taggedFiles: row.taggedFileAttachments, providerTaggedFiles: request.providerTaggedFiles,
                    userItemID: row.id, draftText: request.restorationDraftText, workflow: request.workflow,
                    workflowMutationGeneration: request.workflowMutationGeneration, anchorRollback: accepted.anchorRollback,
                    autoEffortSelection: request.autoEffortSelection,
                    options: .init(
                        skipsSlashExpansion: request.skipsSlashExpansion, stopFence: stop,
                        localComposerCandidate: accepted.localComposerCandidate, initialUserItemID: row.id,
                        restorationDraftText: request.restorationDraftText
                    ),
                    providerSwitchPreparation: acceptedHandover
                )
            },
            rejectedPresentation: rejectedPresentation,
            enqueue: { turn, session, command, stop, receipt in
                let row = turn.publication.item
                let routing = links.inputRouting(for: session, hasImages: !row.attachments.isEmpty)
                guard claim.attempt.permitsDelivery(
                    runID: session.runID, runAttemptID: session.activeRunAttemptID, routing: routing
                ) else { return stale }
                let route = routing.composer
                if route == .followUp, !row.attachments.isEmpty || !row.taggedFileAttachments.isEmpty {
                    return AgentSessionAttachmentRuntime.activeSendRefusalMessage
                }
                switch route {
                case .codex, .start:
                    enqueueCanonicalStart(turn, claim: claim, host: host, stop: stop, receipt: receipt)
                case .waitingInstruction:
                    links.enqueueCanonicalWaitingInstruction(
                        command: command, text: turn.message, row: row, providerTaggedFiles: turn.providerTaggedFiles,
                        stop: stop, localComposerCandidate: turn.options.localComposerCandidate,
                        skipsSlashExpansion: request.skipsSlashExpansion, receipt: receipt
                    )
                case let .steer(steering):
                    guard links.submitActiveProviderSteering(
                        steering, session: session, wrappedText: turn.message, attachmentsToSend: row.attachments,
                        taggedFilesToSend: row.taggedFileAttachments, trimmedText: request.steeringDraftText,
                        userItem: row, localComposerCandidate: turn.options.localComposerCandidate,
                        skipsSlashExpansion: request.skipsSlashExpansion, providerTaggedFiles: turn.providerTaggedFiles,
                        originatingCommand: command
                    ) else { return stale }
                    owner.usage.enqueueUserTurnEstimate(message: turn.message, attachments: row.attachments, for: session)
                    receipt.settle(.accepted)
                case .followUp:
                    owner.usage.enqueueUserTurnEstimate(message: turn.message, attachments: row.attachments, for: session)
                    session.pendingInstructions.append(.init(
                        providerText: turn.message, localDraftText: request.followUpDraftText,
                        stopFence: stop, skipsSlashExpansion: request.skipsSlashExpansion
                    ))
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained)
                    receipt.settle(.accepted)
                case .restartClaudeForImages:
                    guard let service = owner.execution else { return stale }
                    enqueueCanonicalAttachmentRestart(
                        turn, claim: claim, host: host, stop: stop, receipt: receipt,
                        service: service, afterStop: afterAttachmentRestartStop, finished: attachmentRestartFinished
                    )
                }
                return nil
            },
            didAccept: { turn, session in
                recordCanonicalInputAcceptance(
                    request, row: turn.publication.item, session: session, host: host, links: links
                )
            }
        )
    }

    private func recordCanonicalInputAcceptance(
        _ request: CanonicalInputRequest, row: AgentChatItem, session: AgentTabSession,
        host: AgentSessionRuntimeHost, links: AgentSessionLinkExecutionRuntime
    ) {
        let owner = host.scope
        if let endpoint = links.agentSessionLinkObserverEndpoint(tabID: session.tabID) {
            session.observerWaitRelease = (session.runID, session.activeRunAttemptID, AgentSessionLinkRuntimeBridge.shared.acceptLocalInput(for: endpoint))
            links.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .localUserWon)
        }
        let settings = host.modelRouterSettingsStore
        func defaultAudit(_ enabled: Bool) -> AgentAutomationTurnAudit.Feature {
            .init(configured: enabled, eligible: false, judgmentRequested: false, decision: enabled ? .ineligible : .disabled)
        }
        session.appendAutomationAudit(.init(
            turnID: row.id, createdAt: row.timestamp,
            router: request.routerAudit ?? defaultAudit(settings.modelRouterConfiguration().enabled),
            autoEffort: request.autoEffortAudit ?? defaultAudit(settings.autoEffortEnabled()),
            acceptedProviderRaw: session.selectedAgent.rawValue, acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: session.selectedReasoningEffortRaw, reprompt: request.repromptAudit
        ))
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        owner.persistence.scheduleSave(for: session)
        links.wakeInputWaiters(
            session: session, message: request.steeringMessage,
            environment: host.canonicalInputEnvironment(for: session), isManaged: false
        )
        if session.mcpControlContext != nil, session.runState == .running, !session.isMCPInstructionDispatchInProgress,
           session.selectedAgent != .codexExec, links.inputRouting(for: session, hasImages: false).activeSteering == nil
        {
            owner.mcp.signalMCPInstructionDeliveredFireAndForget(for: session)
        }
    }

    /// Transfer to the exact session's serial gate. Once queued, the draft claim and the
    /// mutable transcript are no longer inputs to launch authority.
    @discardableResult
    private func enqueueCanonicalStart(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        stop: AgentRunStartStopFence, receipt: AgentSessionMessageDelivery.Receipt
    ) -> Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never> {
        let command = turn.publication.command
        let session = command.writer.session
        let agent = session.selectedAgent
        let ticket = agent == .codexExec ? session.codexDispatchSerialGate.issueTicket() : nil
        let fallback = ticket.map { ticket in
            AgentTabSession.CodexFallbackSubmissionContext(
                queueID: UUID(), providerText: turn.message, attachments: turn.attachments,
                taggedFileAttachments: turn.taggedFiles, draftText: turn.draftText,
                optimisticUserItemID: turn.userItemID, origin: .manual, dispatchTicket: ticket,
                stopFence: stop, isLocalUserInput: true,
                requiredSteerTurn: claim.attempt.requiresActiveSteering ? claim.attempt.target.expectedCodexTurn : nil
            )
        }
        // Active Codex input can release the composer after its immutable payload enters
        // the serial queue. An idle start still owns its pending-start claim until launch.
        claim.cancellation.admitProducer(transferringToActiveRunQueue: ticket != nil)
        return command.writer.scope.retainMessageEffect(for: session) { [self, host] in
            defer { claim.cancellation.releaseProducer() }
            var runnerOwnsComposerOrigin = false
            defer {
                if !runnerOwnsComposerOrigin {
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained)
                }
            }
            if let ticket, await !session.codexDispatchSerialGate.awaitTurn(ticket) {
                let message = "The input queue stopped before sending this message."
                receipt.settle(.notDispatched(message))
                return .preDispatchRejected(message: message)
            }
            defer {
                if let ticket {
                    session.codexDispatchSerialGate.finish(ticket)
                }
            }
            guard command.isCurrent, !claim.cancellation.isWithdrawn, session.selectedAgent == agent,
                  stop.permitsStart(of: session), !Task.isCancelled,
                  claim.attempt.permitsDelivery(to: session, links: command.writer.scope.linkExecution, hasImages: !turn.attachments.isEmpty)
            else {
                let message = "The originating session or Stop state changed before provider dispatch."
                receipt.settle(.notDispatched(message))
                return .preDispatchRejected(message: message)
            }
            let launch = await launchCanonicalTurn(turn, host: host, stop: stop, fallback: fallback, receipt: receipt)
            runnerOwnsComposerOrigin = launch.runnerOwnsComposerOrigin
            return launch.outcome
        }
    }

    private func enqueueCanonicalAttachmentRestart(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        stop: AgentRunStartStopFence, receipt: AgentSessionMessageDelivery.Receipt,
        service: AgentModeRunService, afterStop: (@MainActor () async -> Void)?, finished: (@MainActor () -> Void)?
    ) {
        let command = turn.publication.command
        let session = command.writer.session
        let cancelled = "This scheduled run was cancelled by Stop."
        claim.cancellation.admitProducer()
        command.writer.scope.retainMessageEffect(for: session) { [self, host] in
            defer { claim.cancellation.releaseProducer() }
            var runnerOwnsComposerOrigin = false
            defer {
                if !runnerOwnsComposerOrigin {
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained)
                }
            }
            defer { finished?() }
            guard command.isCurrent, !claim.cancellation.isWithdrawn, stop.permitsStart(of: session) else {
                receipt.settle(.notDispatched(cancelled))
                return
            }
            await service.cancelRun(tabID: session.tabID, session: session)
            await afterStop?()
            guard command.isCurrent, !claim.cancellation.isWithdrawn, session.persistentSessionBindingIdentity == stop.binding,
                  session.stopState.cancellationCount == stop.cancellationCount + 1, !Task.isCancelled
            else {
                receipt.settle(.notDispatched(cancelled))
                return
            }
            let launch = await launchCanonicalTurn(
                turn, host: host, stop: AgentRunStartStopFence(session: session), fallback: nil, receipt: receipt
            )
            runnerOwnsComposerOrigin = launch.runnerOwnsComposerOrigin
        }
    }

    private func launchCanonicalTurn(
        _ turn: PreparedTurn, host: AgentSessionRuntimeHost, stop: AgentRunStartStopFence,
        fallback: AgentTabSession.CodexFallbackSubmissionContext?, receipt: AgentSessionMessageDelivery.Receipt
    ) async -> (outcome: CodexAgentModeCoordinator.NativeSendOutcome?, runnerOwnsComposerOrigin: Bool) {
        var options = turn.options
        options.stopFence = stop
        let startup = AgentRunStartOutcomeRecorder()
        receipt.armPreWriteDelivery(stopFence: stop)
        startup.preWriteDelivery = receipt
        if turn.providerSwitchPreparation?.agent == .antigravity, let links = host.scope.linkExecution {
            startup.recoverUnwrittenProviderSwitch = { dispatchID in
                await links.providerSwitchRecoverUnwrittenDispatch(
                    session: turn.publication.command.writer.session, dispatchID: dispatchID, inputID: turn.userItemID
                ) {
                    receipt.settle(.notDispatched(AgentProviderHandover.antigravityBudgetRefusalMessage))
                }
            }
        }
        if turn.providerSwitchPreparation?.agent == .codexExec, fallback?.isLocalUserInput == true,
           let links = host.scope.linkExecution
        {
            startup.recoverRejectedCodexStart = { ownership, message in
                guard turn.publication.command.isCurrent else { return }
                await links.providerSwitchRecoverRejectedCodexStart(
                    session: turn.publication.command.writer.session, ownership: ownership, inputID: turn.userItemID
                ) {
                    receipt.settle(.notDispatched(message))
                }
            }
        }
        let recoversUnwrittenProviderSwitch = startup.recoverUnwrittenProviderSwitch != nil
        let outcome = await host.startCanonicalRequest(
            command: turn.publication.command, message: turn.message, attachments: turn.attachments,
            taggedFileAttachments: turn.providerTaggedFiles, codexFallbackContext: fallback,
            autoEffortSelection: turn.autoEffortSelection, options: options, outcome: startup,
            providerSwitchPreparation: turn.providerSwitchPreparation
        )
        switch outcome {
        case let .preDispatchRejected(message):
            receipt.settle(.notDispatched(message))
        case .failed, .cancelled, .stale:
            receipt.settle(.deliveryUncertain("The provider did not confirm delivery of this message. Review it before resending."))
        case .sent, .queuedFallback:
            receipt.settle(.accepted)
            if turn.publication.membership.isCurrent {
                turn.publication.command.writer.session.deferredActiveAgentRunTimerRollback = nil
            }
        case nil:
            switch startup.outcome {
            case .accepted:
                // Async runners (ACP, Claude) keep the receipt unsettled until the physical
                // provider-write boundary so pre-write startup refusals can roll back or report.
                if !recoversUnwrittenProviderSwitch, !startup.hasTransferredPreWriteDelivery {
                    receipt.settle(.accepted)
                }
            case let .startFailed(message):
                receipt.settle(.notDispatched(message ?? "The provider could not start this message."))
            }
        }
        // Stamping provenance here would change the exact row that an unwritten handover or
        // pre-write startup refusal can still restore.
        let runnerOwnsPreWriteRecovery = recoversUnwrittenProviderSwitch || startup.hasTransferredPreWriteDelivery
        return (outcome, outcome == nil && runnerOwnsPreWriteRecovery && startup.outcome.didStart)
    }

    #if DEBUG
        func test_captureCanonicalPublication(
            claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
            session: AgentTabSession, item: AgentChatItem
        ) -> CanonicalPublication? {
            let owner = claim.scope
            guard let command = dispatchCommand(for: claim, on: session) else { return nil }
            return captureCanonicalPublication(
                claim: claim,
                hostIsCurrent: { host.scope === owner && owner.executableHost === host && host.workspaceActivation?.isCurrent == true },
                command: command,
                item: item
            )
        }

        enum CanonicalSubmission {
            case queued(Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>)
            case refused(recovered: Bool)
        }

        func test_submitCanonicalTurn(
            _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost
        ) -> CanonicalSubmission {
            let owner = claim.scope
            let publication = turn.publication
            let session = publication.command.writer.session
            var task: Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>?
            var recovered = false
            _ = owner.messageDelivery.submit(
                publicationFailure: Self.staleTargetMessage,
                publish: { turn },
                restore: { [self] turn, message in
                    recovered = restoreUnsentInput(turn.rollbackPayload, claim: claim, message: message, rejectedPresentation: nil)
                    return recovered
                },
                record: { [self] turn, kind, message in recordInputDiagnostic(turn.publication, outcome: kind, message: message) },
                enqueue: { turn, receipt in
                    guard let stop = turn.options.stopFence ?? claim.cancellation.pendingStartFence(for: session),
                          permitsTransfer(
                              publication,
                              claim: claim,
                              hostIsCurrent: { host.scope === owner && owner.executableHost === host && host.workspaceActivation?.isCurrent == true },
                              stop: stop
                          ) else { return Self.staleTargetMessage }
                    task = enqueueCanonicalStart(turn, claim: claim, host: host, stop: stop, receipt: receipt)
                    return nil
                },
                didEnqueue: { _ in }
            )
            if let task {
                return .queued(task)
            }
            return .refused(recovered: recovered)
        }

        func test_rollbackCanonicalPublication(
            _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, message: String
        ) -> Bool {
            rollbackCanonicalPublication(turn.rollbackPayload, claim: claim, message: message)
        }
    #endif
}
