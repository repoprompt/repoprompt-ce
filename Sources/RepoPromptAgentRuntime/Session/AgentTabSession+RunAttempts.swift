import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package extension AgentTabSession {
    /// The last row may still be a provisional user submission while its predecessor
    /// settles. Only a known requestless start can seal a live row without output.
    func preserveRequestReplyBeforeContinuation() {
        guard !runState.isActive, let index = transcript.turns.indices.last,
              transcript.turns[index].request != nil, transcript.turns[index].recordedRequestReply == nil
        else { return }
        // This annotation changes no user inputs. Preserve an outstanding commit
        // and avoid suspending reads when a continuation is refused before startup.
        let canonicalCommitPending = localInputCanonicalCommitPending
        transcript.turns[index].preserveRequestReply()
        localInputCanonicalCommitPending = canonicalCommitPending
        isDirty = true
    }

    func beginCodexCompactionAttempt() {
        preserveRequestReplyBeforeContinuation()
        if activeRunOwnership == nil {
            beginRunAttempt(source: "codex.compaction")
        }
        codexPendingTurnKind = .compact
        runState = .running
    }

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

    @discardableResult
    func beginRunAttempt(source: String, attemptID: UUID = UUID(), beginsProviderRun: Bool = true) -> AgentRunOwnership {
        claudeProviderOutputBoundary = nil
        claudeLiveSuccessorTurnIDs.removeAll()
        claudeAcceptedHostTurnIDs.removeAll()
        claudeLegacyHostTurnIDs.removeAll()
        clearClaudeCooperativeSettlementHolds()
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
        activeRunAttemptStartSequenceIndex = (attemptID: ownership.attemptID, startSequenceIndex: nextSequenceIndex)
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
        timestampUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> AgentRunProgressAcceptance {
        let result = runLifecycle.recordProgress(
            ownership: ownership,
            kind: kind,
            stage: stage,
            retryIntent: retryIntent,
            timestampUptimeNanoseconds: timestampUptimeNanoseconds
        )
        recordRunProgressDiagnostic(result, kind: kind, stage: stage)
        return result
    }

    @discardableResult
    func acceptRunProgress(_ signal: AgentRunProgressSignal) -> AgentRunProgressAcceptance {
        let result = runLifecycle.acceptProgress(signal)
        recordRunProgressDiagnostic(result, kind: signal.kind, stage: signal.stage)
        return result
    }

    @discardableResult
    func endRunAttempt(ifCurrent ownership: AgentRunOwnership, source: String) -> Bool {
        guard runLifecycle.endAttempt(ifCurrent: ownership) else { return false }
        if activeRunAttemptStartSequenceIndex?.attemptID == ownership.attemptID {
            activeRunAttemptStartSequenceIndex = nil
        }
        noteMonitorObservationInputsChanged()
        recordRunAttemptEnded(ownership, source: source)
        return true
    }

    @discardableResult
    func endCurrentRunAttempt(source: String) -> Bool {
        guard let ownership = activeRunOwnership else { return false }
        guard runLifecycle.endAttempt(ifCurrent: ownership) else { return false }
        if activeRunAttemptStartSequenceIndex?.attemptID == ownership.attemptID {
            activeRunAttemptStartSequenceIndex = nil
        }
        noteMonitorObservationInputsChanged()
        recordRunAttemptEnded(ownership, source: source)
        return true
    }

    @discardableResult
    func endRunAttempt(ifCurrentAttemptID attemptID: UUID, source: String) -> Bool {
        guard let ownership = activeRunOwnership, ownership.attemptID == attemptID else { return false }
        return endRunAttempt(ifCurrent: ownership, source: source)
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
