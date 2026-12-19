import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Required terminal effects belong to the link executor, independently of presentation.
extension AgentSessionLinkExecutionRuntime {
    /// Register the actual producer before its first MainActor turn. Its receipt outlives phase,
    /// command admission and private coordinator handles, but never the producer's real exit.
    func trackSelfCompactProducer(_ task: Task<Void, Never>, for session: TabSession, requestID: UUID) {
        let effectID = UUID()
        pendingSelfCompactEffects[effectID] = .init(session: session, requestID: requestID, task: task)
        session.noteMonitorObservationInputsChanged()
        Task { @MainActor [weak self] in
            await task.value
            self?.finishSelfCompactEffect(effectID, session: session, requestID: requestID)
        }
    }

    func hasPendingSelfCompactEffects(for session: TabSession, requestID: UUID? = nil) -> Bool {
        pendingSelfCompactEffects.values.contains {
            $0.session === session && (requestID == nil || $0.requestID == requestID)
        }
    }

    /// Shared host resources outlive every owner-held effect, including removed/replaced objects.
    func hasPendingSelfCompactEffects() -> Bool {
        !pendingSelfCompactEffects.isEmpty
    }

    func drainPendingSelfCompactEffects() async {
        await drainSelfCompactEffects(session: nil, requestID: nil)
    }

    /// Cancellation of a waiter must neither cancel an original producer nor acknowledge its exit.
    /// No current-writer check: originating effects remain joinable during retirement/replacement.
    func drainPendingSelfCompactEffects(for session: TabSession, requestID: UUID? = nil) async {
        await drainSelfCompactEffects(session: session, requestID: requestID)
    }

    private func drainSelfCompactEffects(session: TabSession?, requestID: UUID?) async {
        while true {
            let effects = pendingSelfCompactEffects.filter { effect in
                (session.map { effect.value.session === $0 } ?? true)
                    && (requestID == nil || effect.value.requestID == requestID)
            }
            guard !effects.isEmpty else { return }
            for (effectID, effect) in effects {
                await effect.task.value
                finishSelfCompactEffect(effectID, session: effect.session, requestID: effect.requestID)
            }
        }
    }

    private func finishSelfCompactEffect(_ effectID: UUID, session: TabSession, requestID: UUID) {
        guard let effect = pendingSelfCompactEffects[effectID],
              effect.session === session, effect.requestID == requestID else { return }
        pendingSelfCompactEffects.removeValue(forKey: effectID)
        // Wake only after releasing the exact receipt; an earlier state event can see it pending.
        session.noteMonitorObservationInputsChanged()
    }

    /// Readiness for this request's dedicated continuation note. The generic ACP background-compaction
    /// hold exists so a new prompt cannot cancel a compaction that may still be running. A note is
    /// dispatched only after this request's own compaction was verified (a correlated native success
    /// or a vouched ACP context drop), so that hold no longer protects anything, and starting the
    /// note ends it. Every other holder, including an unverified attempt, still waits it out.
    static func agentSelfCompactNoteReadinessSnapshot(
        session: TabSession,
        requestID: UUID
    ) -> AgentSessionLinkDeliveryReadiness.Snapshot {
        var snapshot = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session,
            endpointMatchesGrant: true,
            isClosing: false,
            ignoresComposerSubmissionInFlight: true,
            ignoresSelfCompactRequestID: requestID
        )
        if let active = session.selfCompactState.active,
           active.id == requestID,
           active.compactTurnSucceeded == true,
           active.acpCompletionUnverified != true
        {
            snapshot.backgroundCompactionSettling = false
        }
        return snapshot
    }

    func agentSelfCompactTerminalSettled(
        session: TabSession,
        revision: AgentRunTerminalCommitRevision,
        publication: AgentRunTerminalPublicationResult,
        teardownSettled: @escaping AgentDispatchCondition
    ) {
        let overflowOrigin = admitClaudeOverflowCompaction(session: session, revision: revision, publication: publication)
        if session.selfCompactState.active?.phase == .scheduled {
            let requestID = session.selfCompactState.active?.id
            let task = agentSelfCompactScheduler(for: session).terminalSettled(
                runID: revision.expectedRunID,
                runAttemptID: revision.ownership.attemptID,
                terminalState: revision.terminalState,
                publication: publication,
                successorClaimed: revision.successorKind != nil,
                verifiedOverflowOrigin: overflowOrigin,
                teardownSettled: teardownSettled
            )
            if let task, let requestID {
                trackSelfCompactProducer(task, for: session, requestID: requestID)
            }
        } else if let completion = session.selfCompactNativeCompletion {
            let rowCount = completion.acceptsCompactTerminal(revision, publication: publication)
                ? agentSelfCompactACPNewAssistantOrToolRows(session) : nil
            completion.compactTurnSettled(
                revision: revision,
                publication: publication,
                teardownSettled: { [weak self, weak session] in
                    guard teardownSettled() else { return false }
                    guard session?.selfCompactState.active?.claudeOverflowHoldID != nil else { return true }
                    guard let runID = revision.expectedRunID else { return false }
                    return self?.activeMCPToolProbe?(runID) == false
                },
                assistantOrToolRowCount: rowCount,
                vouchedTokenCount: session.vouchedContextCount?.tokens
            )
        }
    }

    private func admitClaudeOverflowCompaction(
        session: TabSession, revision: AgentRunTerminalCommitRevision, publication: AgentRunTerminalPublicationResult
    ) -> Bool {
        guard case .accepted(successorEpoch: nil) = publication,
              revision.failureReason == .contextExhausted, revision.terminalState == .failed,
              revision.successorKind == nil, let runID = revision.expectedRunID,
              let hold = session.activeClaudeContextAutoWakeHold,
              hold.recoveryOriginAttemptID == revision.ownership.attemptID,
              let conversation = hold.conversationID, conversation == session.providerSessionID,
              session.claudeOverflowRecoveryAttemptedConversation != conversation,
              session.selfCompactState.active == nil, !session.selfCompactPersistenceWarning,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let generation = endpoint.persistentBindingGeneration,
              agentSelfCompactHasExclusiveWriter(session, endpoint: endpoint)
        else { return false }
        let owner = AgentSelfCompactOwner(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, persistentBindingGeneration: generation,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            runID: runID, runAttemptID: revision.ownership.attemptID
        )
        var attempt = AgentSelfCompactAttempt(
            idempotencyKey: UUID().uuidString, note: "Host context recovery (no continuation)", owner: owner
        )
        attempt.admittedSupport = .claudeCode
        attempt.claudeOverflowHoldID = hold.id
        attempt.compactProviderConversation = conversation
        session.claudeOverflowRecoveryAttemptedConversation = conversation
        session.selfCompactState.active = attempt
        return true
    }

    func agentSelfCompactCancelForAcceptedLocalInput(_ session: TabSession) {
        guard session.selfCompactState.active != nil else { return }
        agentSelfCompactScheduler(for: session).cancelForAcceptedLocalInput()
        session.selfCompactNativeCompletion?.supersedeForOrdinaryInput()
    }

    fileprivate static func publishSelfCompactStateChange(
        previous: AgentSelfCompactState, state: AgentSelfCompactState,
        session: TabSession, runtime: AgentSessionLinkExecutionRuntime?, includesCancellation: Bool
    ) {
        if previous.active?.claudeOverflowHoldID != nil, state.active == nil,
           state.latest?.completionVerified != true, session.activeClaudeContextAutoWakeHold != nil
        {
            session.appendItem(AgentChatItem.system("Claude context recovery could not be verified. Auto-wake stays paused.", sequenceIndex: session.nextSequenceIndex))
            runtime?.updateBindingsFromSession(session)
        } else if previous.active != nil, state.active == nil {
            let row: AgentChatItem? = switch state.latest?.outcome {
            case .cancelled where includesCancellation:
                AgentChatItem.selfCompactionCancelled(sequenceIndex: session.nextSequenceIndex)
            case .failed:
                AgentChatItem.selfCompactionCouldNotStart(sequenceIndex: session.nextSequenceIndex)
            default:
                nil
            }
            if let row {
                session.appendItem(row)
                runtime?.updateBindingsFromSession(session)
            }
        }
        runtime?.scheduleSave(for: session)
        runtime?.requestUIRefresh(tabID: session.tabID, urgent: true)
    }

    private func agentSelfCompactScheduler(for session: TabSession) -> AgentSelfCompactTerminalScheduler {
        AgentSelfCompactTerminalScheduler(
            host: SessionLinkSelfCompactSchedulerHost(runtime: self, session: session)
        )
    }

    fileprivate func agentSelfCompactOwnerIsCurrent(
        _ owner: AgentSelfCompactOwner,
        session: TabSession
    ) -> Bool {
        guard sessions[owner.tabID] === session,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: owner.tabID)
        else { return false }
        return endpoint.windowID == owner.windowID
            && endpoint.workspaceID == owner.workspaceID
            && endpoint.tabID == owner.tabID
            && endpoint.sessionID == owner.sessionID
            && endpoint.persistentBindingGeneration == owner.persistentBindingGeneration
            && endpoint.bindingTransitionGeneration == owner.bindingTransitionGeneration
            && agentSelfCompactHasExclusiveWriter(session, endpoint: endpoint)
    }

    /// Evaluation can release a stale parked note without requiring a send that the note itself
    /// blocks. SelfCompact remains the lifecycle owner; an attempted note is never settled here.
    func agentSelfCompactSettleStaleParkedNote(_ session: TabSession) {
        guard let attempt = session.selfCompactState.active,
              attempt.phase == .parked, !attempt.noteDispatchStarted
        else { return }
        var state = session.selfCompactState
        if state.cancelStaleParkedNote(for: session) {
            session.selfCompactState = state
            scheduleSave(for: session)
            return
        }
        let completion = session.selfCompactNativeCompletion ?? agentSelfCompactNativeCompletion(for: session)
        completion.cancelUnattemptedNoteIfOwnerLost(.init(requestID: attempt.id, stage: .note))
    }

    /// The acquisition hold ends only after the correlated compact terminal has been verified.
    /// A Codex success event alone can set `compactTurnSucceeded` before that terminal arrives.
    func agentSelfCompactHoldsWakeAcquisition(_ session: TabSession) -> Bool {
        guard let attempt = session.selfCompactState.active else { return false }
        switch attempt.phase {
        case .awaitingNoteBoundary, .noteDispatchPending, .dispatchingNote, .parked:
            return session.selfCompactVerifiedWakeRequestID != attempt.id
        case .scheduled, .compactDispatchPending, .dispatchingCompact, .awaitingCompactTurn, .acpSettling:
            return true
        }
    }

    /// A wake that has not started preparation owns no provider boundary and may wait while this
    /// already-admitted self-compaction starts. Ordinary send and MCP admission remain unchanged.
    func agentSelfCompactCanIgnoreParkedWake(_ session: TabSession) -> Bool {
        guard let attempt = session.oversight.pendingAutoWake,
              !attempt.isManual, !attempt.isPeriodic,
              attempt.phase == .scheduled || attempt.phase == .awaitingSettlement,
              attempt.physicalOutcome == .notAttempted,
              attempt.periodicProducerDispatchID == nil, attempt.periodicProducerTask == nil,
              agentSessionLinkObserverEndpoint(tabID: session.tabID) == attempt.observerEndpoint,
              agentSessionLinkPromptClaimStore.pendingClaim(
                  dispatchID: .autoWake(wakeID: attempt.wakeID),
                  observerSessionID: attempt.observerEndpoint.sessionID
              ) == nil
        else { return false }
        return true
    }

    /// Only event-driven wakes can carry this note; periodic prompting remains excluded.
    func agentSelfCompactBlocksNotificationWake(_ session: TabSession) -> Bool {
        guard session.selfCompactState.blocksAutomaticWake else { return false }
        guard !agentSelfCompactHoldsWakeAcquisition(session),
              let owner = session.selfCompactState.verifiedParkedNoteOwner else { return true }
        return !agentSelfCompactOwnerIsCurrent(owner, session: session)
    }

    fileprivate func agentSelfCompactDispatchNative(
        requestID: UUID,
        session: TabSession,
        support: AgentSessionLinkCompactSupport,
        stillAdmissible: @escaping @MainActor () -> Bool,
        physicalStartIsSafe: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard let owner = session.selfCompactState.active?.owner,
              stillAdmissible(),
              let target = makeComposerSubmitTarget(tabID: owner.tabID, session: session),
              target.route == .existingAgentSession,
              target.expectedSourceAgentSessionID == owner.sessionID
        else { return false }
        let ownerIsCurrent: AgentDispatchCondition = { [weak self, weak session] in
            guard let self, let session else { return false }
            return agentSelfCompactOwnerIsCurrent(owner, session: session)
        }
        session.selfCompactNoteOwnerIsCurrent = ownerIsCurrent
        session.selfCompactDispatchIsCurrent = { [weak session] in
            guard let session, ownerIsCurrent(), let active = session.selfCompactState.active,
                  active.id == requestID,
                  active.phase == .dispatchingCompact || active.phase == .awaitingCompactTurn
            else { return false }
            // Claude and ACP can return from run startup before their compact transport write.
            if let holdID = active.claudeOverflowHoldID {
                guard session.activeClaudeContextAutoWakeHold?.id == holdID,
                      session.providerSessionID == active.compactProviderConversation else { return false }
            }
            return physicalStartIsSafe()
        }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
        )
        guard let claim = claimComposerSubmitAttempt(attempt) else { return false }
        defer { releaseComposerSubmitClaim(claim) }
        guard let command = claim.command else { return false }

        let ready: @MainActor () -> Bool = { [weak self] in
            guard let self, selfCompactClaimIsReady(claim, session: session, stillAdmissible: stillAdmissible),
                  command.identity.workspaceID == owner.workspaceID
            else { return false }
            var snapshot = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                session: session,
                endpointMatchesGrant: agentSelfCompactOwnerIsCurrent(owner, session: session),
                isClosing: false,
                ignoresComposerSubmissionInFlight: true,
                ignoresSelfCompactRequestID: requestID
            )
            if agentSelfCompactCanIgnoreParkedWake(session) {
                snapshot.pendingOversightAutoWake = false
            }
            return AgentSessionLinkDeliveryReadiness.evaluate(snapshot: snapshot) == .ready
        }
        guard ready() else { return false }

        // The fixed system row and attempt state are saved before any native command. The note
        // itself is never written to provider-replayed row text.
        let row = if session.selfCompactState.active?.claudeOverflowHoldID != nil {
            AgentChatItem.system("Recovering Claude context with one native compaction.", sequenceIndex: session.nextSequenceIndex)
        } else {
            AgentChatItem.selfCompactionRequest(sequenceIndex: session.nextSequenceIndex)
        }
        session.appendItem(row)
        updateBindingsFromSession(session)
        requestUIRefresh(tabID: owner.tabID, urgent: true)
        if case .failure = await flushSaveRequired(writer: command.writer) {
            if let index = session.items.firstIndex(where: { $0.id == row.id }) {
                _ = session.removeItem(at: index)
            }
            _ = await flushSaveRequired(writer: command.writer)
            return false
        }
        guard ready() else { return false }
        var state = session.selfCompactState
        if let holdID = state.active?.claudeOverflowHoldID {
            guard session.activeClaudeContextAutoWakeHold?.id == holdID,
                  state.active?.compactProviderConversation == session.providerSessionID else { return false }
        } else {
            state.active?.compactProviderConversation = support == .codex
                ? session.codexConversationID : session.providerSessionID
        }
        state.active?.usedTokensBeforeCompact = session.vouchedContextCount?.tokens
        session.selfCompactState = state
        session.selfCompactNativeCompletion = agentSelfCompactNativeCompletion(for: session)
        let result = await agentSessionLinkDispatchNativeCompact(
            session: session,
            tabID: owner.tabID,
            support: support,
            isStillAdmissible: ready,
            selfCompactDispatchID: .init(requestID: requestID, stage: .compact)
        )
        return result == .started
    }

    private func agentSelfCompactNativeCompletion(
        for session: TabSession
    ) -> AgentSelfCompactNativeCompletionCoordinator {
        AgentSelfCompactNativeCompletionCoordinator(
            host: SessionLinkSelfCompactNativeCompletionHost(runtime: self, session: session)
        )
    }

    private func selfCompactClaimIsReady(
        _ claim: AgentComposerSubmitClaim, session: TabSession, stillAdmissible: @MainActor () -> Bool
    ) -> Bool {
        stillAdmissible() && composerSubmitClaimIsCurrent(claim)
            && !AgentSessionLinkExecutionRuntime.agentSessionLinkCompactHasQueuedProviderWork(session)
    }

    fileprivate func agentSelfCompactDispatchNote(
        requestID: UUID,
        session: TabSession,
        stillAdmissible: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard stillAdmissible(), let owner = session.selfCompactState.active?.owner,
              let target = makeComposerSubmitTarget(tabID: owner.tabID, session: session),
              target.route == .existingAgentSession,
              target.expectedSourceAgentSessionID == owner.sessionID
        else { return false }
        let submit = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
        )
        guard let claim = claimComposerSubmitAttempt(submit) else { return false }
        defer { releaseComposerSubmitClaim(claim) }
        guard let command = claim.command else { return false }
        let ready: @MainActor () -> Bool = { [weak self] in
            guard let self, selfCompactClaimIsReady(claim, session: session, stillAdmissible: stillAdmissible),
                  agentSelfCompactOwnerIsCurrent(owner, session: session),
                  command.identity.workspaceID == owner.workspaceID
            else { return false }
            return AgentSessionLinkDeliveryReadiness.evaluate(
                snapshot: Self.agentSelfCompactNoteReadinessSnapshot(session: session, requestID: requestID)
            ) == .ready
        }
        guard ready(), let note = session.selfCompactState.active?.note else { return false }
        var state = session.selfCompactState
        state.active?.phase = .dispatchingNote
        session.selfCompactState = state
        guard case .success = await flushSaveRequired(writer: command.writer),
              ready()
        else { return false }
        let recorder = AgentRunStartOutcomeRecorder()
        _ = await startAgentRun(
            command: command,
            initialMessage: AgentSelfCompactNoteEnvelope.frame(note),
            directStartOptions: .selfCompactNote(requestID: requestID),
            startOutcome: recorder,
            providerSwitchPreparation: nil
        )
        return recorder.outcome.didStart
    }

    /// Assistant and tool rows appended after the ACP compact command was issued. Nil when this
    /// turn was not an ACP self-compact command, which the detector treats as an unknown shape.
    private func agentSelfCompactACPNewAssistantOrToolRows(_ session: TabSession) -> Int? {
        guard let baseline = session.selfCompactACPCommandItemIDs else { return nil }
        session.selfCompactACPCommandItemIDs = nil
        return session.items.reduce(into: 0) { count, item in
            guard !baseline.contains(item.id) else { return }
            switch item.kind {
            case .assistant, .assistantInline, .toolCall, .toolResult:
                count += 1
            case .user, .system, .error, .thinking:
                break
            }
        }
    }
}

@MainActor
private final class SessionLinkSelfCompactSchedulerHost: AgentSelfCompactTerminalSchedulerHost {
    private weak var runtime: AgentSessionLinkExecutionRuntime?
    private weak var session: AgentTabSession?

    init(runtime: AgentSessionLinkExecutionRuntime, session: AgentTabSession) {
        self.runtime = runtime
        self.session = session
    }

    func loadSelfCompactState() -> AgentSelfCompactState {
        session?.selfCompactState ?? .init()
    }

    func storeSelfCompactState(_ state: AgentSelfCompactState) {
        guard let session else { return }
        let previous = session.selfCompactState
        session.selfCompactState = state
        AgentSessionLinkExecutionRuntime.publishSelfCompactStateChange(
            previous: previous,
            state: state,
            session: session,
            runtime: runtime,
            includesCancellation: true
        )
    }

    func isCurrentSelfCompactOwner(_ owner: AgentSelfCompactOwner) -> Bool {
        guard let runtime, let session else { return false }
        return runtime.agentSelfCompactOwnerIsCurrent(owner, session: session)
    }

    func hasActiveTools(runID: UUID) -> Bool {
        // Unknown drain state must block both admission and physical start.
        runtime?.activeMCPToolProbe?(runID) ?? true
    }

    func resolveCompactSupport() async -> AgentSessionLinkCompactSupport {
        guard let runtime, let session else { return .notSupported }
        return await runtime.agentSessionLinkCompactSupport(for: session)
    }

    func dispatchNativeCompact(
        requestID: UUID,
        support: AgentSessionLinkCompactSupport,
        stillAdmissible: @escaping AgentDispatchCondition,
        physicalStartIsSafe: @escaping AgentDispatchCondition
    ) async -> Bool {
        guard let runtime, let session else { return false }
        return await runtime.agentSelfCompactDispatchNative(
            requestID: requestID,
            session: session,
            support: support,
            stillAdmissible: stillAdmissible,
            physicalStartIsSafe: physicalStartIsSafe
        )
    }
}

@MainActor
private final class SessionLinkSelfCompactNativeCompletionHost: AgentSelfCompactNativeCompletionHost {
    private weak var runtime: AgentSessionLinkExecutionRuntime?
    private weak var session: AgentTabSession?

    init(runtime: AgentSessionLinkExecutionRuntime, session: AgentTabSession) {
        self.runtime = runtime
        self.session = session
    }

    func loadSelfCompactState() -> AgentSelfCompactState {
        session?.selfCompactState ?? .init()
    }

    func storeSelfCompactState(_ state: AgentSelfCompactState) {
        guard let session else { return }
        let previous = session.selfCompactState
        session.selfCompactState = state
        if previous.active?.acpCompletionUnverified != true,
           state.active?.acpCompletionUnverified == true
        {
            session.appendItem(
                AgentChatItem.selfCompactionCompletionUnverified(sequenceIndex: session.nextSequenceIndex)
            )
            runtime?.updateBindingsFromSession(session)
        }
        AgentSessionLinkExecutionRuntime.publishSelfCompactStateChange(
            previous: previous,
            state: state,
            session: session,
            runtime: runtime,
            includesCancellation: false
        )
    }

    func isCurrentSelfCompactOwner(_ owner: AgentSelfCompactOwner) -> Bool {
        guard let runtime, let session else { return false }
        return runtime.agentSelfCompactOwnerIsCurrent(owner, session: session)
    }

    func dispatchSelfCompactNote(
        requestID: UUID,
        stillAdmissible: @escaping AgentDispatchCondition
    ) async -> Bool {
        guard let runtime, let session else { return false }
        return await runtime.agentSelfCompactDispatchNote(
            requestID: requestID,
            session: session,
            stillAdmissible: stillAdmissible
        )
    }

    func verifyOverflowCompletion(_ attempt: AgentSelfCompactAttempt) -> Bool {
        guard let runtime, let session, let runID = attempt.compactRunID,
              runtime.activeMCPToolProbe?(runID) == false,
              let hold = session.activeClaudeContextAutoWakeHold, hold.id == attempt.claudeOverflowHoldID,
              session.providerSessionID == attempt.compactProviderConversation,
              ClaudeOverflowRecoveryPolicy.hasHeadroom(
                  postTokens: attempt.claudePostCompactTokens,
                  window: session.observationContextLoad?.windowTokens
              )
        else { return false }
        session.clearClaudeContextAutoWakeHold(matching: hold)
        session.appendItem(
            AgentChatItem.system(
                "Claude context recovered. Auto-wake can resume for new work.",
                sequenceIndex: session.nextSequenceIndex
            )
        )
        runtime.updateBindingsFromSession(session)
        return true
    }

    func selfCompactProducerStarted(requestID: UUID, task: Task<Void, Never>) {
        guard let session else { return }
        runtime?.trackSelfCompactProducer(task, for: session, requestID: requestID)
    }
}
