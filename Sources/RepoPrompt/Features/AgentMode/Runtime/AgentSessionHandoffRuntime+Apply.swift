import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentSessionHandoffRuntime {
    struct ProviderSwitchDestination {
        struct ParameterChange {
            let writes: [ACPModelParameterSelection]
            let selections: [ACPModelParameterSelection]
        }

        let agent: AgentProviderKind
        let model: String
        let payload: String
        let cutoff: UUID?
        let parameters: ParameterChange?
    }

    enum ProviderSwitchCommit {
        case replace(ProviderSwitchDestination)
        case discard
    }

    enum ProviderSwitchCommitResult {
        case applied
        case refused
        case failed(String)
    }

    func detachProviderForSwitch(
        claim: AgentSessionComposerSubmitClaim, mutationID: UUID,
        retirementOverride: (@MainActor (AgentTabSession) async -> Void)?
    ) -> (@MainActor () async -> Void)? {
        guard let command = claim.command, switchWriterIsCurrent(claim, mutationID: mutationID),
              !command.writer.session.subscriptionAccountBinding.blocksProviderOperations,
              providerSwitchMutation?.phase == .preparing, let host = claim.scope.executableHost,
              updateProviderSwitchMutation(mutationID, phase: .detached)
        else { return nil }
        return host.detachProviderResourcesForRetirement(command.writer.session, retirementOverride: retirementOverride)
    }

    /// Stage and persist an already-prepared switch against the original writer. An error after
    /// the write boundary leaves the result staged because the write may have taken effect.
    func commitProviderSwitch(
        _ change: ProviderSwitchCommit, claim: AgentSessionComposerSubmitClaim, mutationID: UUID,
        rollback: ProviderSwitchRollback, message: String,
        presentFailure: @MainActor (String) -> Bool,
        beforeSave: (@MainActor (AgentTabSession) -> Void)?
    ) async -> ProviderSwitchCommitResult {
        guard let command = claim.command, switchWriterIsCurrent(claim, mutationID: mutationID) else { return .refused }
        let session = command.writer.session
        let owner = command.writer.scope
        guard !session.subscriptionAccountBinding.blocksProviderOperations,
              session.pendingHandoff == rollback.handoff else { return .refused }
        let outcome: String
        switch change {
        case let .replace(destination):
            guard providerSwitchMutation?.phase == .detached,
                  let host = owner.executableHost, let links = owner.linkExecution else { return .refused }
            host.clearProviderContextForProviderSwitch(session)
            session.selectedAgent = destination.agent
            session.selectedModelRaw = destination.model
            if destination.agent.usesClaudeTooling,
               let effort = ClaudeModelSpecifier(raw: destination.model).explicitEffortLevel
            {
                session.selectedClaudeEffortRaw = effort.rawValue
            }
            if destination.agent != rollback.agent || destination.model != rollback.model {
                session.selectedReasoningEffortRaw = nil
            }
            if let parameters = destination.parameters {
                session.recordAcceptedACPModelParameterWrite(parameters.writes)
                session.acpModelParameterSelections = parameters.selections
            }
            session.pendingHandoff = .init(
                payload: destination.payload, createdAt: Date(), sourceItemID: destination.cutoff,
                providerSwitchDelivery: .ready
            )
            links.agentSessionLinkReoweSupplementForRebuiltProviderContext(for: session)
            outcome = "applied"
        case .discard:
            guard providerSwitchMutation?.phase == .preparing, rollback.handoff.providerSwitchDelivery != nil,
                  providerSwitchTransitionAdmission(session, ownsComposerClaim: true, resolvingHandoff: rollback.handoff).isAdmissible(forcing: false)
            else { return .refused }
            session.pendingHandoff.clearAfterSend()
            outcome = "discarded"
        }

        let staged = session.pendingHandoff
        let notice = AgentChatItem.system(
            message, sequenceIndex: session.nextSequenceIndex,
            recoveryDiagnostic: .init(reason: "providerSwitch", outcome: outcome, text: message)
        )
        session.appendItem(notice)
        session.isDirty = true
        _ = updateProviderSwitchMutation(mutationID, phase: .staged)
        owner.presentation.bindingChanged(session)
        beforeSave?(session)
        var phase: AgentSessionRequiredSavePhase = .beforeWrite
        let result = await owner.persistence.flushSaveRequired(writer: command.writer, observingSavePhase: { phase = $0 })
        switch result {
        case .success:
            guard switchWriterIsCurrent(claim, mutationID: mutationID), session.pendingHandoff == staged else { return .refused }
            owner.presentation.bindingChanged(session)
            return .applied
        case let .failure(failure):
            if switchWriterIsCurrent(claim, mutationID: mutationID), session.pendingHandoff == staged {
                if phase == .beforeWrite {
                    rollback.restore(session)
                    removeProviderSwitchNotice(noticeID: notice.id, from: session)
                }
                if !presentFailure(failure.message) {
                    session.appendItem(.error(failure.message, sequenceIndex: session.nextSequenceIndex))
                }
                owner.presentation.bindingChanged(session)
            } else {
                _ = presentFailure(failure.message)
            }
            return .failed(failure.message)
        }
    }

    /// Prepare the next *user* message to start a new provider conversation after Claude context
    /// overflow. This action sends nothing and commits the cleared resumable ID and staged handoff
    /// under one composer claim.
    func continueFreshAfterClaudeOverflow(
        _ session: AgentTabSession,
        expectedHoldID: UUID,
        claudeCoordinator: ClaudeAgentModeCoordinator,
        onBindingsChanged: @MainActor (AgentTabSession) -> Void
    ) async -> Bool {
        guard let owner = scope, let links = owner.linkExecution,
              let hold = session.activeClaudeContextAutoWakeHold, hold.id == expectedHoldID,
              let conversation = session.providerSessionID,
              session.selfCompactState.active == nil, !links.hasPendingSelfCompactEffects(for: session),
              let target = links.makeComposerSubmitTarget(tabID: session.tabID, session: session),
              let claim = links.claimComposerSubmitAttempt(.init(
                  id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
              ))
        else { return false }
        defer { links.releaseComposerSubmitClaim(claim) }
        guard let command = claim.command, links.composerSubmitClaimIsCurrent(claim) else { return false }
        let readiness = AgentSessionLinkDeliveryReadiness.snapshot(
            session: session, endpointMatchesGrant: command.isCurrent, isClosing: false,
            ignoresComposerSubmissionInFlight: true
        )
        guard AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness) == .ready,
              !AgentSessionLinkExecutionRuntime.agentSessionLinkCompactHasQueuedProviderWork(session),
              let preparation = prepareRecovery(for: session, sourceTabName: "", transcriptXML: "")
        else { return false }

        let priorHandoff = session.pendingHandoff
        let oldCleanup = session.providerCleanupHandle
        let fence = AgentRunStartStopFence(session: session)
        guard let staged = stageRecovery(preparation, initialThreadContextBlock: nil, overflowRecovery: true)
        else { return false }
        // Commit the resumable ID and staged handoff in the same save, under the same composer
        // claim. Detached shutdown cannot restore the old ID or capture the replacement process.
        claudeCoordinator.prepareFreshConversationAfterOverflow(session)
        let row = AgentChatItem.system("Fresh Claude conversation prepared. Send a new message to continue in this session.", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let saved = await links.flushSaveRequired(writer: command.writer)
        guard command.isCurrent, links.composerSubmitClaimIsCurrent(claim),
              !session.runState.isActive, session.providerSessionID == nil, session.pendingHandoff == staged
        else { return false }
        switch saved {
        case .success:
            session.clearClaudeContextAutoWakeHold(matching: hold)
            session.contextUsageSnapshot = nil
            session.contextCompactedAt = nil
            session.noteLiveContextUsageReport(contextUsedTokens: nil, promptTokens: nil, modelContextWindow: 0)
            onBindingsChanged(session)
            return fence.permitsStart(of: session)
        case .failure:
            session.providerSessionID = conversation
            session.providerCleanupHandle = oldCleanup
            session.pendingHandoff = priorHandoff
            if let index = session.items.firstIndex(where: { $0.id == row.id }) {
                _ = session.removeItem(at: index)
            }
            _ = await links.flushSaveRequired(writer: command.writer)
            onBindingsChanged(session)
            return false
        }
    }

    private func switchWriterIsCurrent(_ claim: AgentSessionComposerSubmitClaim, mutationID: UUID) -> Bool {
        guard let command = claim.command, let mutation = providerSwitchMutation, mutation.id == mutationID,
              mutation.writer == command.identity, claim.scope.handoff === self,
              claim.scope.submissions.isCurrent(claim), command.isCurrent,
              let host = claim.scope.executableHost else { return false }
        #if DEBUG
            return host.workspaceActivation?.owns(scope: claim.scope, route: host.route) ?? true
        #else
            return host.workspaceActivation?.owns(scope: claim.scope, route: host.route) ?? false
        #endif
    }

    private func removeProviderSwitchNotice(noticeID: UUID, from session: AgentTabSession) {
        if let index = session.items.firstIndex(where: { $0.id == noticeID }) { _ = session.removeItem(at: index) }
        for turn in session.transcript.turns.indices {
            for span in session.transcript.turns[turn].responseSpans.indices {
                session.transcript.turns[turn].responseSpans[span].activities.removeAll { $0.id == noticeID }
            }
            session.transcript.turns[turn].summary?.recoveryDiagnostics?.removeAll { $0.id == noticeID }
        }
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
    }

    @MainActor
    struct ProviderSwitchRollback {
        let agent: AgentProviderKind
        let model: String
        let effort: String?
        let claudeEffort: String?
        let parameters: [ACPModelParameterSelection]
        let providerID: String?
        let cleanup: ProviderConversationCleanupHandle?
        let codexID: String?
        let rollout: String?
        let codexInstructionMode: CodexThreadInstructionMode?
        let codexContextWindowSelectionRaw: String?
        let codexWindowResumeThreadID: String?
        let codexModel: String?
        let codexEffort: String?
        let computerUseActivation: CodexComputerUseActivation?
        // In-flight arming IDs belong to the async arming call, not rollback.
        let context: AgentTabSession.ProviderSwitchContextSnapshot
        let handoff: AgentPendingHandoffState

        init(_ session: AgentTabSession) {
            agent = session.selectedAgent
            model = session.selectedModelRaw
            effort = session.selectedReasoningEffortRaw
            claudeEffort = session.selectedClaudeEffortRaw
            parameters = session.acpModelParameterSelections
            providerID = session.providerSessionID
            cleanup = session.providerCleanupHandle
            codexID = session.codexConversationID
            rollout = session.codexRolloutPath
            codexInstructionMode = session.codexInstructionMode
            codexContextWindowSelectionRaw = session.codexContextWindowSelectionRaw
            codexWindowResumeThreadID = session.codexWindowResumeThreadID
            codexModel = session.codexModel
            codexEffort = session.codexReasoningEffort
            computerUseActivation = session.pendingCodexComputerUseActivation
            context = session.captureProviderSwitchContext()
            handoff = session.pendingHandoff
        }

        func restore(_ session: AgentTabSession) {
            session.selectedAgent = agent
            session.selectedModelRaw = model
            session.selectedReasoningEffortRaw = effort
            session.selectedClaudeEffortRaw = claudeEffort
            session.acpModelParameterSelections = parameters
            session.providerSessionID = providerID
            session.providerCleanupHandle = cleanup
            session.codexConversationID = codexID
            session.codexRolloutPath = rollout
            session.codexInstructionMode = codexInstructionMode
            session.codexContextWindowSelectionRaw = codexContextWindowSelectionRaw
            session.codexWindowResumeThreadID = codexWindowResumeThreadID
            session.codexModel = codexModel
            session.codexReasoningEffort = codexEffort
            session.pendingCodexComputerUseActivation = computerUseActivation
            session.restoreProviderSwitchContext(context)
            session.pendingHandoff = handoff
            session.isDirty = true
        }
    }
}

extension AgentSessionRuntimeHost {
    /// Transfers runtime ownership without suspension. The returned cleanup touches only captured
    /// instances, so a deadline may stop waiting without retiring a same-tab successor.
    func detachProviderResourcesForRetirement(
        _ session: AgentTabSession, retirementOverride: (@MainActor (AgentTabSession) async -> Void)? = nil
    ) -> (@MainActor () async -> Void) {
        let provider = session.provider
        session.provider = nil
        let acp = session.acpController
        session.acpController = nil
        let codex = codexCoordinator.detachForWorkspaceSwitchFinalizeSync(session, runIDs: [])
        let claude = claudeCoordinator.detachForWorkspaceSwitchFinalizeSync(session)
        let codexCoordinator = codexCoordinator
        let claudeCoordinator = claudeCoordinator
        return {
            if let retirementOverride {
                await retirementOverride(session)
                return
            }
            if let provider {
                await provider.dispose()
            }
            if let acp {
                await acp.cancelPrompt()
                await acp.shutdown()
            }
            if let codex {
                await codexCoordinator.retireDetachedControllerForWorkspaceSwitch(codex)
            }
            if let claude {
                await claudeCoordinator.retireDetachedControllerForWorkspaceSwitch(claude, discardedSession: session)
            }
        }
    }

    fileprivate func clearProviderContextForProviderSwitch(_ session: AgentTabSession) {
        codexCoordinator.clearCodexSessionState(session)
        claudeCoordinator.rotateClaudeRuntimeEpoch(for: session)
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        session.contextUsageSnapshot = nil
        session.contextCompactedAt = nil
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
    }
}
