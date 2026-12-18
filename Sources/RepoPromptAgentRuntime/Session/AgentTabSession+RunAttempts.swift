import Foundation
import OSLog
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

private let quietWakeLogger = Logger(subsystem: "com.repoprompt.agents", category: "AntigravityQuietWake")

@MainActor
package extension AgentTabSession {
    /// Claude can signal the next turn while the previous one is still publishing.
    /// The barrier already marks the session busy. Writing true again would revoke its dequeue.
    func markClaudeProviderTurnPending() {
        guard runLifecycle.queuedFollowUpReservation == nil else { return }
        mcpFollowUpRunPending = true
    }

    func installRunAttemptTerminalResources(
        ownership: AgentRunOwnership,
        prepare: @escaping AgentRunAttemptTerminalResources.Prepare
    ) {
        runLifecycle.installTerminalResources(ownership: ownership, prepare: prepare)
    }

    func claimRunAttemptTerminalTeardown(
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState
    ) -> AgentRunAttemptTerminalResources.Teardown? {
        runLifecycle.claimTerminalTeardown(ownership: ownership, terminalState: terminalState)
    }

    private func currentQuietBaseline() -> AgentRunQuietLedger.Baseline? {
        guard !runState.isActive,
              derivedTranscriptSyncState == AgentSessionTranscriptRuntime.syncState(
                  for: self, projectionProtection: transcriptProjectionProtection
              ),
              let turn = transcript.turns.last, turn.retentionTier == .full else { return nil }
        let local = turn.quietLocal ?? AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: turn.conclusionActivityID, completedAt: turn.completedAt)
        guard local.completedAt != nil else { return nil }
        return .init(turnID: turn.id, local: local, sourceRevision: sourceItemsRevision)
    }

    @discardableResult
    func beginRunAttempt(source: String, attemptID: UUID = UUID(), beginsProviderRun: Bool = true) -> AgentRunOwnership {
        claudeProviderOutputBoundary = nil
        claudeLiveSuccessorTurnIDs.removeAll()
        claudeAcceptedHostTurnIDs.removeAll()
        claudeLegacyHostTurnIDs.removeAll()
        clearClaudeCooperativeSettlementHolds()
        let baseline = currentQuietBaseline()
        // Host-specific responsibilities stay here: Codex routing resets and
        // exactly-once MCP prepared-epoch consumption. The neutral attempt
        // initialization (terminal-state reset + tracker begin) is delegated
        // to the facade, which preserves the installed run ID.
        codexAuthoritativeActiveTurn = nil
        codexAnonymousActiveTurn = nil
        codexRoutingObservedTurnID = nil
        codexPendingSteerLifecycleReconciliation = nil
        codexNativeStartupDisposition = nil
        var turnEpoch: AgentRunTurnEpoch?
        if var context = mcpControlContext {
            turnEpoch = context.preparedEpoch ?? context.currentEpoch
            if context.preparedEpoch != nil {
                context.preparedEpoch = nil
                mcpControlContext = context
            }
        }
        let ownership = runLifecycle.beginAttempt(
            context: .init(
                tabID: tabID,
                persistentSessionID: activeAgentSessionID,
                persistentBindingGeneration: persistentSessionBindingIdentity?.generation,
                bindingTransitionGeneration: bindingTransitionGeneration,
                turnEpoch: turnEpoch
            ),
            attemptID: attemptID
        )
        // Cancellation/startup-failure bookkeeping can manufacture a terminal-only attempt.
        // That is not the pending input's provider prologue and must not retire its capability.
        if beginsProviderRun { composerStartCancellation?.runAttemptBegan(on: self) }
        if pendingHandoff.providerSwitchDelivery == .sending,
           let proof = pendingHandoff.providerSwitchDispatch
        {
            if pendingHandoff.isStagedForSend, proof.binding == currentRestorationBindingToken,
               proof.stopFence.permitsStart(of: self),
               !AgentSessionLinkDeliveryReadiness.providerSwitchNeedsReview(self, excluding: proof.acceptedInputID),
               let associated = proof.associatingRun(ownership)
            {
                // Association borrows existing value identities; it owns no runtime lifetime.
                pendingHandoff.providerSwitchDispatch = associated
            } else {
                // A second start cannot adopt this attempt's proof, even at the same binding.
                pendingHandoff.isStagedForSend = false
            }
        }
        let previousFacts = quietLedger.facts
        quietLedger.begin(owner: ownership, startKey: nextSequenceIndex, provider: .init(agentKind: selectedAgent), baseline: baseline)
        if previousFacts != quietLedger.facts {
            noteMonitorObservationInputsChanged()
        }
        #if DEBUG
            perfRecorder.increment("run.lifecycle.attempt.started")
            perfRecorder.increment("run.lifecycle.attempt.started.source.\(source)")
            perfRecorder.event(
                "run.lifecycle.attemptStarted",
                tabID: tabID,
                fields: [
                    "source": source,
                    "attemptID": perfRecorder.shortID(ownership.attemptID),
                    "bindingGeneration": perfRecorder.shortID(ownership.binding.generation),
                    "persistentBindingGeneration": perfRecorder.shortID(ownership.binding.persistentBindingGeneration),
                    "bindingTransitionGeneration": String(ownership.binding.bindingTransitionGeneration),
                    "persistentSessionID": perfRecorder.shortID(ownership.binding.persistentSessionID)
                ]
            )
        #endif
        return ownership
    }

    func isCurrentRunAttempt(_ ownership: AgentRunOwnership, expectedRunID: UUID? = nil) -> Bool {
        runLifecycle.isCurrentAttempt(ownership, expectedRunID: expectedRunID)
    }

    func isCurrentRunAttemptForCurrentBinding(
        _ ownership: AgentRunOwnership,
        expectedRunID: UUID? = nil
    ) -> Bool {
        guard isCurrentRunAttempt(ownership, expectedRunID: expectedRunID) else { return false }
        return ownership.binding.tabID == tabID
            && ownership.binding.persistentSessionID == activeAgentSessionID
            && ownership.binding.persistentBindingGeneration == persistentSessionBindingIdentity?.generation
            && ownership.binding.bindingTransitionGeneration == bindingTransitionGeneration
            && !bindingTransitionInProgress
    }

    @discardableResult
    func recordRunProgress(
        ownership: AgentRunOwnership,
        kind: AgentRunLivenessSignalKind,
        stage: AgentRunLifecycleStage,
        retryIntent: AgentRunRetryIntent = .none,
        timestampUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds,
        quietDeclarationRepresentation: Bool = false
    ) -> AgentRunProgressAcceptance {
        let result = runLifecycle.recordProgress(
            ownership: ownership,
            kind: kind,
            stage: stage,
            retryIntent: retryIntent,
            timestampUptimeNanoseconds: timestampUptimeNanoseconds
        )
        noteQuietProgress(result, kind: kind, stage: stage, retryIntent: retryIntent, quietDeclarationRepresentation: quietDeclarationRepresentation)
        recordRunProgressDiagnostic(result, kind: kind, stage: stage)
        return result
    }

    @discardableResult
    func acceptRunProgress(_ signal: AgentRunProgressSignal) -> AgentRunProgressAcceptance {
        let result = runLifecycle.acceptProgress(signal)
        noteQuietProgress(result, kind: signal.kind, stage: signal.stage, retryIntent: signal.retryIntent)
        recordRunProgressDiagnostic(result, kind: signal.kind, stage: signal.stage)
        return result
    }

    @discardableResult
    func endRunAttempt(ifCurrent ownership: AgentRunOwnership, source: String) -> Bool {
        let ownsQuietSource = isCurrentRunAttemptForCurrentBinding(ownership)
        guard runLifecycle.endAttempt(ifCurrent: ownership) else { return false }
        if ownsQuietSource { _ = quietLedger.end(owner: ownership, authoritativeOwner: ownership) }
        noteMonitorObservationInputsChanged()
        recordRunAttemptEnded(ownership, source: source)
        return true
    }

    @discardableResult
    func endCurrentRunAttempt(source: String) -> Bool {
        guard let ownership = activeRunOwnership else { return false }
        let ownsQuietSource = isCurrentRunAttemptForCurrentBinding(ownership)
        guard runLifecycle.endAttempt(ifCurrent: ownership) else { return false }
        if ownsQuietSource { _ = quietLedger.end(owner: ownership, authoritativeOwner: ownership) }
        noteMonitorObservationInputsChanged()
        recordRunAttemptEnded(ownership, source: source)
        return true
    }

    @discardableResult
    func endRunAttempt(ifCurrentAttemptID attemptID: UUID, source: String) -> Bool {
        guard let ownership = activeRunOwnership, ownership.attemptID == attemptID else { return false }
        return endRunAttempt(ifCurrent: ownership, source: source)
    }

    private func noteQuietProgress(
        _ acceptance: AgentRunProgressAcceptance,
        kind: AgentRunLivenessSignalKind,
        stage: AgentRunLifecycleStage,
        retryIntent: AgentRunRetryIntent,
        quietDeclarationRepresentation: Bool = false
    ) {
        guard case let .accepted(snapshot) = acceptance,
              isCurrentRunAttemptForCurrentBinding(snapshot.ownership)
        else { return }
        if quietDeclarationRepresentation, kind == .toolActivity, stage == .running, retryIntent == .none { return }
        if kind == .toolActivity || kind == .interaction || stage == .waitingForInteraction
            || stage == .retrying || stage == .cancelling || retryIntent != .none
        {
            quietLedger.noteOccurrence(owner: snapshot.ownership, reason: .progress)
        }
    }

    /// Accepted synchronous task boundary only, never called by an unqualified provider callback.
    func noteAcceptedTaskInput() {
        guard let owner = activeRunOwnership, isCurrentRunAttemptForCurrentBinding(owner) else { return }
        quietLedger.noteOccurrence(owner: owner, reason: .taskInput)
    }

    /// Correlation owners call before a heuristic join can acquire an apparently exact UUID.
    /// Uses the existing irreversible attempt veto; diagnostic attribution is not authority.
    func noteUncertainToolCorrelation() {
        guard let owner = activeRunOwnership, isCurrentRunAttemptForCurrentBinding(owner) else { return }
        quietLedger.noteOccurrence(owner: owner, reason: .correlation)
    }

    var hasOwnPendingQuietInteraction: Bool {
        let snapshot = AgentSessionLinkDeliveryReadiness.snapshot(
            session: self, endpointMatchesGrant: true, isClosing: false
        )
        return snapshot.hasWaitingPrompt || snapshot.hasPendingAskUser || snapshot.hasPendingUserInputRequest
            || snapshot.hasPendingApproval || snapshot.hasPendingPermissionsRequest
            || snapshot.hasPendingMCPElicitationRequest || snapshot.hasPendingApplyEditsReview
            || snapshot.hasPendingWorktreeMergeReview || hasActiveCodexHookGateOperation
    }

    func noteAcceptedStream(_ result: AIStreamResult, owner: AgentRunOwnership) {
        guard isCurrentRunAttemptForCurrentBinding(owner) else { return }
        if result.type == "content" || result.type == "final_content" {
            quietLedger.noteDeclarationAssistantText(owner: owner, text: result.text ?? "")
        }
        if quietLedger.quietMode(owner: owner) == .exactZeroToolToken {
            quietLedger.noteAcceptedStream(result, owner: owner)
            return
        }
        if result.type == "tool_call" || result.type == "tool_result",
           selectedAgent == .claudeCode,
           RepoPromptToolNameResolver.canonicalRepoPromptToolName(result.toolName) == MCPWindowToolName.selfNoop,
           result.toolInvocationID != nil,
           AgentRunQuietLedger.isValidCorrelationString(result.claudeToolUseID),
           // The Claude translator intentionally leaves host-owned error verdicts nil. The
           // exact successful host result remains mandatory at the terminal association fence.
           result.type == "tool_call" || result.toolIsError != true,
           quietLedger.routineWakeID(owner: owner) != nil
        {
            // The normal tracker must still resolve the exact host/native join before terminal.
            return
        }
        #if DEBUG
            if result.type == "tool_call" || result.type == "tool_result",
               test_quietDeclarationMembership?(result) == true { return }
        #endif
        quietLedger.noteAcceptedStream(result, owner: owner)
    }

    func sealQuietCheckIn(owner: AgentRunOwnership, terminalState: AgentSessionRunState, normal: Bool, hasSuccessor: Bool) {
        #if DEBUG
            test_beforeQuietMetadataSeal?()
            test_observeQuietSealEligibility?(normal)
        #endif
        guard isCurrentRunAttemptForCurrentBinding(owner) else { return }
        if hasOwnPendingQuietInteraction { quietLedger.noteOccurrence(owner: owner, reason: .interaction) }
        // Only positively routine candidates need a range. No history materialization or stored
        // array offset: binary-search the already ordered live suffix. Missing retained rows fail open.
        let start = normal && terminalState == .completed && !hasSuccessor ? quietLedger.candidateStartKey(owner: owner) : nil
        let rows = start.map { quietSourceSuffix(in: items, startKey: $0) } ?? items[items.endIndex...]
        let maskRevision = quietLedger.displayMaskRevision
        let revision = sourceItemsRevision
        var certified = false
        if let baseline = quietLedger.baseline(owner: owner), let wakeID = quietLedger.routineWakeID(owner: owner),
           quietLedger.canCertify(
               owner: owner,
               terminalState: terminalState,
               normal: normal,
               hasSuccessor: hasSuccessor,
               endKey: nextSequenceIndex - 1,
               rangeIsComplete: start != nil,
               rows: rows
           )
        {
            let members = rows.indices.filter { rows[$0].kind != .system || rows[$0].id == wakeID }
            certified = stampQuietCheckInMembers(
                members.map { (index: $0, id: rows[$0].id) }, wakeID: wakeID,
                turnID: baseline.turnID, baseline: baseline.local, expectedSourceRevision: revision,
                examinedRows: members.map { rows[$0] },
                beforeSourceChange: {
                    self.quietLedger.settle(
                        owner: owner, terminalState: terminalState, classifiesQuietCheckIn: true,
                        hasSuccessor: hasSuccessor, endKey: self.nextSequenceIndex - 1,
                        rangeIsComplete: start != nil, rows: rows
                    )?.isQuiet == true
                }
            )
        }
        if !certified {
            // The saved canonical reply alone cannot distinguish a withheld hint from a failed seal.
            if terminalState == .completed, selectedAgent == .antigravity,
               let last = items.last, last.kind == .assistant,
               let firstKey = quietLedger.startKey(owner: owner), last.sequenceIndex >= firstKey,
               last.text == AgentQuietCheckInMode.exactToken,
               let evidence = quietLedger.tokenEvidenceSummary(owner: owner)
            {
                let inventory = acpController?.antigravityToolInventory
                quietWakeLogger.notice("Uncertified token \(evidence, privacy: .public) inventoryPresent=\(inventory != nil) inventoryEmpty=\(inventory == .empty) inventoryUncertain=\(inventory == .uncertain) normal=\(normal) successor=\(hasSuccessor)")
            }
            quietLedger.settle(
                owner: owner, terminalState: terminalState, classifiesQuietCheckIn: false,
                hasSuccessor: hasSuccessor, endKey: nextSequenceIndex - 1,
                rangeIsComplete: start != nil, rows: rows
            )
        }
        quietDisplayMaskDidChange(since: maskRevision)
    }

    func quietRunFacts(capturedState: AgentSessionRunState) -> AgentRunQuietFacts? {
        guard !bindingTransitionInProgress else { return nil }
        if let owner = activeRunOwnership, !isCurrentRunAttemptForCurrentBinding(owner) { return nil }
        return quietLedger.sourceFacts(owner: activeRunOwnership, capturedState: capturedState)
    }

    /// Share the same lifetime with every actual old-marker producer, including ordinary new-owner
    /// native reentry. Claim-cache entries and acknowledged auth replay do not retain it.
    func retainQuietMarkerProducer(for claim: AgentSessionLinkOutboundPromptClaim?) -> AgentQuietMarkerProducerLifetime? {
        guard let claim, let wakeID = claim.dispatchID.autoWakeID,
              let binding = currentRestorationBindingToken,
              var attempt = oversight.pendingAutoWake, attempt.wakeID == wakeID,
              let endpoint = claim.passive?.observerEndpoint, attempt.observerEndpoint == endpoint,
              endpoint.tabID == tabID, endpoint.sessionID == activeAgentSessionID,
              endpoint.persistentBindingGeneration == persistentSessionBindingIdentity?.generation,
              endpoint.bindingTransitionGeneration == bindingTransitionGeneration
        else { return nil }
        // Callback membership belongs to the already-quiet wake, not a later claim's qualification.
        // Attention or claim-cache loss may make this producer ordinary while it can still accept
        // the old wake's marker. Only creating a new cohort requires routine qualification.
        if let lifetime = attempt.quietMarkerProducerLifetime {
            return lifetime
        }
        guard claim.routineQuietMode != nil else { return nil }
        let lifetime = AgentQuietMarkerProducerLifetime(wakeID: wakeID, binding: binding, session: self)
        attempt.quietMarkerProducerLifetime = lifetime
        oversight.pendingAutoWake = attempt
        return lifetime
    }

    /// Existing source/projection mutation owners supply their indexed proof. No new address list,
    /// pending map, baseline snapshot, or per-item history traversal is created.
    func reconcileQuietSourceIDs(previousLiveIDs: Set<UUID> = [], previousAnchors: [UUID: AgentTranscriptAnchor] = [:]) {
        let currentIDs = liveItemIDs
        let currentAnchors = fullTranscriptProjection.rowAnchorIndex
        let maskRevision = quietLedger.displayMaskRevision
        quietLedger.reconcileSourceIDs(
            wasMaterialized: { previousLiveIDs.contains($0) || previousAnchors[$0] != nil },
            isRetained: { currentIDs.contains($0) || currentAnchors[$0] != nil }
        )
        quietDisplayMaskDidChange(since: maskRevision)
    }

    func discardMaterializedQuietSourceProof() {
        let ids = liveItemIDs
        let anchors = fullTranscriptProjection.rowAnchorIndex
        let maskRevision = quietLedger.displayMaskRevision
        quietLedger.discardSourceProof(isMaterialized: { ids.contains($0) || anchors[$0] != nil })
        quietDisplayMaskDidChange(since: maskRevision)
    }

    func retireQuietUnmaterializedWake(_ wakeID: UUID) {
        let revision = quietLedger.displayMaskRevision
        quietLedger.retireUnmaterializedWake(wakeID)
        quietDisplayMaskDidChange(since: revision)
    }

    func resetQuietLedgerForBinding() {
        let hadMask = !quietLedger.hiddenSourceIDs.isEmpty
        quietLedger = AgentRunQuietLedger()
        uiState.quietTranscriptDisplayCacheStorage = nil
        uiState.quietTranscriptArchiveDisplayCacheStorage = nil
        if hadMask { onQuietDisplayMaskChanged?(self) }
    }

    func quietDisplayMaskDidChange(since revision: UInt64) {
        guard quietLedger.displayMaskRevision != revision else { return }
        uiState.quietTranscriptDisplayCacheStorage = nil
        uiState.quietTranscriptArchiveDisplayCacheStorage = nil
        onQuietDisplayMaskChanged?(self)
    }

    func quietSourceSuffix(in rows: [AgentChatItem], startKey: Int) -> ArraySlice<AgentChatItem> {
        var lower = rows.startIndex
        var upper = rows.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if rows[middle].sequenceIndex < startKey { lower = middle + 1 } else { upper = middle }
        }
        return rows[lower...]
    }

    private func recordRunAttemptEnded(_ ownership: AgentRunOwnership, source: String) {
        #if DEBUG
            perfRecorder.increment("run.lifecycle.attempt.ended")
            perfRecorder.increment("run.lifecycle.attempt.ended.source.\(source)")
            perfRecorder.event(
                "run.lifecycle.attemptEnded",
                tabID: tabID,
                fields: [
                    "source": source,
                    "attemptID": perfRecorder.shortID(ownership.attemptID)
                ]
            )
        #endif
    }

    private func recordRunProgressDiagnostic(
        _ result: AgentRunProgressAcceptance,
        kind: AgentRunLivenessSignalKind,
        stage: AgentRunLifecycleStage
    ) {
        #if DEBUG
            switch result {
            case .accepted:
                if kind == .stageTransition {
                    perfRecorder.increment("run.lifecycle.stage.\(stage.rawValue)", tabID: tabID)
                }
            case let .rejected(reason):
                perfRecorder.increment("run.lifecycle.progress.rejected.\(reason.rawValue)", tabID: tabID)
                perfRecorder.event(
                    "run.lifecycle.progressRejected",
                    tabID: tabID,
                    fields: ["reason": reason.rawValue, "kind": kind.rawValue, "stage": stage.rawValue]
                )
            }
        #endif
    }
}
