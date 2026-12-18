import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentSessionComposerSubmitRuntime {
    nonisolated static let staleTargetMessage = "This composer changed before the message could be sent. Please try again."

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
        guard owner.submissions === self, host.scope === owner, owner.executableHost === host,
              host.workspaceActivation?.isCurrent == true,
              let session = claim.cancellation.runTarget, let command = dispatchCommand(for: claim, on: session),
              let links = owner.linkExecution,
              let stop = request.stopFence ?? claim.cancellation.pendingStartFence(for: session),
              stop.permitsStart(of: session) else { return .refused(stale) }
        if let failure = session.operationAdmissionFailureMessage { return .refused(failure) }
        if let preparation = request.providerSwitchPreparation,
           !links.providerSwitchPreparationIsCurrent(preparation, session: session)
        {
            return .refused(AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
        }
        let provider = session.selectedAgent
        let model = session.selectedModelRaw
        // Waiting replies use a delivery receipt without registering a startup producer.
        // Record the actual transfer so a delayed refusal can restore files above newer typing.
        var releasedFiles = false
        return owner.messageDelivery.submit(
            publicationFailure: stale,
            publish: {
                if session.runState.isActive, session.runState != .waitingForUser {
                    owner.stream.flushPendingAssistantDelta(session)
                }
                links.agentSelfCompactCancelForAcceptedLocalInput(session)
                session.noteAcceptedTaskInput()
                var row = request.row
                row.sequenceIndex = session.nextSequenceIndex
                let handover = request.providerSwitchPreparation?.accepting(row.id, session: session)
                guard let accepted = publishCanonicalInput(
                    row, claim: claim, host: host, command: command,
                    registersLocalComposerOrigin: request.registersLocalComposerOrigin
                ) else { return nil }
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
                    providerSwitchPreparation: handover
                )
            },
            restore: { [self] turn, message in
                restoreUnsentInput(turn, claim: claim, message: message, rejectedPresentation: rejectedPresentation, releasedFiles: releasedFiles)
            },
            record: { [self] turn, kind, message in
                recordInputDiagnostic(turn.publication, outcome: kind, message: message)
            },
            enqueue: { turn, receipt in
                guard session.selectedAgent == provider, session.selectedModelRaw == model,
                      permitsTransfer(turn.publication, claim: claim, host: host, stop: stop)
                else { return stale }

                let row = turn.publication.item
                let route = links.inputRouting(for: session, hasImages: !row.attachments.isEmpty).composer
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
            didEnqueue: { turn in
                let row = turn.publication.item
                if request.consumesPreparedAttachments {
                    if session.userWorkflowSelectionMutationGeneration == request.workflowMutationGeneration {
                        session.selectedWorkflow = nil
                    }
                    let imageIDs = Set(row.attachments.map(\.id))
                    let fileIDs = Set(row.taggedFileAttachments.map(\.id))
                    session.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
                    session.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
                    releasedFiles = !imageIDs.isEmpty || !fileIDs.isEmpty
                }
                recordCanonicalInputAcceptance(request, row: row, session: session, host: host, links: links)
                claim.cancellation.peerInput?.accepted()
                // A transcript projection can normalize the published row. Dispatch owns
                // the original payload now, so nothing reads back that representation.
                owner.presentation.bindingChanged(session)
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

    /// The exact command and user input admitted to this publication. The transcript revision
    /// qualifies rollback. Forward dispatch checks the submitted row and the writer directly.
    @MainActor
    struct CanonicalPublication {
        let attemptID: UUID
        let command: AgentSessionRuntimeStore.Command
        let membership: AgentSessionRuntimeStore.Membership
        let item: AgentChatItem
        let expectedSourceRevision: Int
        let draftGeneration: UInt64
        let workflowGeneration: UInt64

        var acceptedInputIndex: Int? {
            let items = command.writer.session.items
            guard let index = items.firstIndex(where: { $0.id == item.id }), items[index] == item else { return nil }
            return index
        }
    }

    struct PublishedInput {
        let publication: CanonicalPublication
        let anchorRollback: AgentTurnUserAnchorRollbackState
        let localComposerCandidate: UUID?
    }

    /// Publish through the already admitted writer. Presentation supplies text and attachments;
    /// the originating session records its own row, anchor and local-input occurrence.
    private func publishCanonicalInput(
        _ item: AgentChatItem, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command, registersLocalComposerOrigin: Bool
    ) -> PublishedInput? {
        guard let session = claim.cancellation.runTarget,
              let publication = captureCanonicalPublication(claim: claim, host: host, command: command, item: item) else { return nil }
        let anchorRollback = claim.scope.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: item)
        session.appendItem(item)
        claim.cancellation.recordOptimisticInput(item.id, on: session)
        let localComposerCandidate: UUID? = if registersLocalComposerOrigin, publication.membership.isCurrent,
                                               let index = publication.acceptedInputIndex
        {
            session.registerLocalComposerCandidate(itemID: item.id, at: index)
        } else { nil }
        return .init(publication: publication, anchorRollback: anchorRollback, localComposerCandidate: localComposerCandidate)
    }

    private func captureCanonicalPublication(
        claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command, item: AgentChatItem
    ) -> CanonicalPublication? {
        let owner = claim.scope
        let session = command.writer.session
        guard owner.submissions === self, host.scope === owner, owner.executableHost === host,
              host.workspaceActivation?.isCurrent == true,
              command.isCurrent, isCurrent(claim),
              let membership = owner.membership(of: session), !session.items.contains(where: { $0.id == item.id })
        else { return nil }
        return .init(
            attemptID: claim.attempt.id,
            command: command,
            membership: membership,
            item: item,
            expectedSourceRevision: session.sourceItemsRevision &+ 1,
            draftGeneration: session.draftMutationGeneration,
            workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
    }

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
    }

    /// Refusal recovery consumes only the original publication evidence, not fresh admission.
    /// A changed transcript/composer is retained instead of guessing which successor bytes to undo.
    @discardableResult
    private func rollbackCanonicalPublication(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, message: String, releasedFiles: Bool = false
    ) -> Bool {
        let owner = claim.scope
        let receipt = turn.publication
        let session = receipt.command.writer.session
        guard owner.submissions === self, receipt.command.writer.scope === owner, receipt.command.writer.ownsPersistentClaim,
              claim.attempt.id == receipt.attemptID,
              owner.membership(of: session)?.identity == receipt.membership.identity,
              turn.userItemID == receipt.item.id else { return false }
        let draftIsCurrent = session.draftMutationGeneration == receipt.draftGeneration
            || (
                session === claim.sourceSession && session.draftText.isEmpty
                    && session.draftMutationGeneration == claim.cancellation.ownedDraftClearGeneration
            )
        let canRemoveRow = draftIsCurrent && session.userWorkflowSelectionMutationGeneration == receipt.workflowGeneration
            && session.sourceItemsRevision == receipt.expectedSourceRevision && session.items.contains(receipt.item)
        // Streaming may invalidate row removal after the composer released the files.
        // Restore unsent input only to its exact writer, retaining the diagnostic and newer edits.
        guard canRemoveRow || (releasedFiles && receipt.command.writer.isCurrent)
        else { return false }
        let savedHandover = turn.providerSwitchPreparation?.agent == .codexExec && session.pendingHandoff.providerSwitchDelivery == .sending
        let handoffRevision = session.pendingHandoffRevision
        func ownsUnsentTail() -> Bool {
            guard let proof = session.pendingHandoff.providerSwitchDispatch, proof.acceptedInputID == turn.userItemID,
                  proof.dispatchID == nil, proof.runID == nil, proof.stopFence.permitsStart(of: session),
                  session.pendingHandoffRevision == handoffRevision, receipt.command.isCurrent,
                  receipt.item.kind == .user, session.items.last == receipt.item,
                  let tail = session.transcript.turns.last, tail.retentionTier == .full,
                  tail.conclusionActivityID == nil, tail.quietLocal == nil,
                  tail.request == AgentTranscriptRequestAnchor(from: receipt.item) else { return false }
            // Import creates one empty span with the request, before any provider activity.
            guard let span = tail.responseSpans.first else { return true }
            return tail.responseSpans.count == 1 && span.activities.isEmpty && span.providerTurnID == nil
                && span.quietLocal == nil && span.collapsedSummary == nil
        }
        guard !savedHandover || ownsUnsentTail() else { return false }
        // Preserve owed user data before row removal can synchronously notify a presenter.
        let originalDraftIsStillPresent = session.draftMutationGeneration == receipt.draftGeneration
            && session.draftText == turn.draftText
        let draft = claim.cancellation.didRestoreDraft || originalDraftIsStillPresent
            ? "" : (claim.cancellation.takeOwedDraftForRecovery() ?? turn.draftText)
        if let peer = claim.cancellation.peerInput {
            peer.restore()
        } else {
            guard owner.drafts.restoreRejectedSubmission(
                session: session, draftText: draft,
                attachments: turn.attachments, taggedFiles: turn.taggedFiles,
                workflow: turn.workflow, workflowMutationGeneration: turn.workflowMutationGeneration, message: message
            ) else { return false }
        }
        guard canRemoveRow, owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              let index = session.items.firstIndex(of: receipt.item)
        else { return false }
        owner.turnTiming.rollbackAgentTurnUserAnchor(turn.anchorRollback, session: session)
        guard owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              session.items.indices.contains(index), session.items[index] == receipt.item else { return false }
        // The sending save already captured this optimistic request. Drop its full-detail
        // seed before source removal triggers a rebuild that would restore it on reload.
        if savedHandover {
            guard ownsUnsentTail() else { return false }
            session.transcript.turns.removeLast()
        }
        guard session.removeItem(at: index) != nil else { return false }
        guard owner.membership(of: session)?.identity == receipt.membership.identity else { return true }
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        if owner.membership(of: session)?.identity == receipt.membership.identity { owner.persistence.scheduleSave(for: session) }
        return true
    }

    private func permitsTransfer(
        _ publication: CanonicalPublication, claim: AgentSessionComposerSubmitClaim,
        host: AgentSessionRuntimeHost, stop: AgentRunStartStopFence
    ) -> Bool {
        let writer = publication.command.writer
        return writer.scope === claim.scope && claim.scope.executableHost === host
            && host.workspaceActivation?.isCurrent == true && isCurrent(claim)
            && writer.session.composerStartCancellation === claim.cancellation
            && publication.membership.isCurrent && publication.command.isCurrent
            && claim.attempt.id == publication.attemptID && publication.acceptedInputIndex != nil
            && stop.permitsStart(of: writer.session)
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
                stopFence: stop, isLocalUserInput: true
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
                  stop.permitsStart(of: session), !Task.isCancelled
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
            defer { session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained) }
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
            _ = await launchCanonicalTurn(
                turn, host: host, stop: AgentRunStartStopFence(session: session), fallback: nil, receipt: receipt
            )
        }
    }

    private func launchCanonicalTurn(
        _ turn: PreparedTurn, host: AgentSessionRuntimeHost, stop: AgentRunStartStopFence,
        fallback: AgentTabSession.CodexFallbackSubmissionContext?, receipt: AgentSessionMessageDelivery.Receipt
    ) async -> (outcome: CodexAgentModeCoordinator.NativeSendOutcome?, runnerOwnsComposerOrigin: Bool) {
        var options = turn.options
        options.stopFence = stop
        let startup = AgentRunStartOutcomeRecorder()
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
                // ACP startup has taken the input. The late byte check may still prove no write.
                if !recoversUnwrittenProviderSwitch { receipt.settle(.accepted) }
            case let .startFailed(message):
                receipt.settle(.notDispatched(message ?? "The provider could not start this message."))
            }
        }
        // Stamping provenance here would change the exact row that an unwritten handover can still restore.
        return (outcome, outcome == nil && recoversUnwrittenProviderSwitch && startup.outcome.didStart)
    }

    private func restoreUnsentInput(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim,
        message: String, rejectedPresentation: ((String) -> Void)?, releasedFiles: Bool = false
    ) -> Bool {
        // Pending-start Stop has already recovered the input. A late receipt cannot
        // reattach files the user removed after Stop.
        if claim.cancellation.isWithdrawn { return true }
        let restored = rollbackCanonicalPublication(turn, claim: claim, message: message, releasedFiles: releasedFiles)
        let session = turn.publication.command.writer.session
        session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: restored ? .rolledBack : .retained)
        if restored {
            rejectedPresentation?(message)
        }
        return restored
    }

    private func recordInputDiagnostic(_ publication: CanonicalPublication, outcome: AgentSessionMessageDelivery.DiagnosticKind, message: String) {
        let writer = publication.command.writer
        let session = writer.session
        guard writer.ownsPersistentClaim, publication.membership.isCurrent,
              session.items.contains(where: { $0.id == publication.item.id }) else { return }
        let text = "Message \(publication.item.sequenceIndex + 1). \(message)"
        session.appendItem(.system(text, sequenceIndex: session.nextSequenceIndex, recoveryDiagnostic: .init(
            reason: "agentInput", outcome: outcome.rawValue, text: text
        )))
        session.isDirty = true
        writer.scope.presentation.requestUIRefresh(for: session, urgent: true)
        writer.scope.persistence.scheduleSave(for: session)
    }

    #if DEBUG
        func test_captureCanonicalPublication(
            claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
            session: AgentTabSession, item: AgentChatItem
        ) -> CanonicalPublication? {
            guard let command = dispatchCommand(for: claim, on: session) else { return nil }
            return captureCanonicalPublication(claim: claim, host: host, command: command, item: item)
        }

        enum CanonicalSubmission {
            case queued(Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>)
            case refused(recovered: Bool)
        }

        func test_submitCanonicalTurn(
            _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost
        ) -> CanonicalSubmission {
            let publication = turn.publication
            let session = publication.command.writer.session
            var task: Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>?
            var recovered = false
            _ = claim.scope.messageDelivery.submit(
                publicationFailure: Self.staleTargetMessage,
                publish: { turn },
                restore: { [self] turn, message in
                    recovered = restoreUnsentInput(turn, claim: claim, message: message, rejectedPresentation: nil)
                    return recovered
                },
                record: { [self] turn, kind, message in recordInputDiagnostic(turn.publication, outcome: kind, message: message) },
                enqueue: { turn, receipt in
                    guard let stop = turn.options.stopFence ?? claim.cancellation.pendingStartFence(for: session),
                          permitsTransfer(publication, claim: claim, host: host, stop: stop) else { return Self.staleTargetMessage }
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
            rollbackCanonicalPublication(turn, claim: claim, message: message)
        }
    #endif
}
