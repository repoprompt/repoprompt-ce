import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentSessionLinkExecutionRuntime {
    static let periodicWakeMessage = "[Periodic wake-up. Perform only checks or follow-ups previously requested by the user. If none are due, take no action and return to idle. Ignore earlier instructions to use a no-op tool or special check-in reply.]"

    static func agentSessionLinkPeriodicWakeSessionIsIdle(_ session: TabSession) -> Bool {
        AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(session)
    }

    func agentSessionLinkPeriodicWakeIsEligible(
        _ session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        ignoresAutomaticWakePause: Bool = false
    ) -> Bool {
        guard ignoresAutomaticWakePause || !GlobalSettingsStore.shared.automaticWakesPaused(),
              !session.claudeContextBlocksAutoWake,
              session.oversight.periodicIdleWakeEnabled,
              session.permitsBoundOperationAndSave,
              admit(endpoint: endpoint)?.writer.session === session,
              agentSessionLinkPeriodicObserverIsLive(endpoint)
        else { return false }
        guard session.oversight.periodicIdleWakeRequiresOversight else { return true }
        guard let context = agentSessionLinkPromptContext(for: session),
              context.epoch.endpoint == endpoint, context.epoch.allowsSupplement
        else { return false }
        return !context.inventory.isEmpty
    }

    func agentSessionLinkPeriodicInventoryDidChange(for endpoint: DomainAgentSessionLinkEndpointIdentity) {
        guard sessions[endpoint.tabID]?.oversight.periodicIdleWakeRequiresOversight == true else { return }
        agentSessionLinkReconcilePeriodicWake(for: endpoint)
    }

    /// Excludes this producer's own active run and composer claim.
    func agentSessionLinkPeriodicPreparationIsUnblocked(_ session: TabSession) -> Bool {
        session.permitsBoundOperationAndSave && !session.terminalCommitInProgress
            && !session.isChangingExecutionLocation && !session.isPreparingInitialWorktree
            && !session.selfCompactState.blocksAutomaticWake
            && !session.hasPendingDirectSends && session.pendingInstructions.isEmpty && session.pendingACPSteeringInstructions.isEmpty
            && session.pendingClaudeSteeringInstructions.isEmpty
            && session.pendingAskUser == nil && session.pendingUserInputRequest == nil
            && session.pendingApproval == nil && session.pendingPermissionsRequest == nil
            && session.pendingMCPElicitationRequest == nil && session.pendingApplyEditsReview == nil
            && session.pendingWorktreeMergeReview == nil && !session.hasPendingCodexHookReviewWait
            && session.instructionContinuation == nil
    }

    func agentSessionLinkReconcilePeriodicWake(for endpoint: DomainAgentSessionLinkEndpointIdentity) {
        guard let session = sessions[endpoint.tabID] else { return }
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint else {
            if session.oversight.periodicEndpoint == endpoint { session.oversight.retirePeriodicScheduling() }
            return
        }
        agentSelfCompactSettleStaleParkedNote(session)
        agentSessionLinkReleasePeriodicACPContinuationSlot(for: session)
        if session.oversight.periodicEndpoint != endpoint {
            session.oversight.retirePeriodicScheduling()
            session.oversight.periodicEndpoint = endpoint
        }
        if session.oversight.periodicObservation == nil,
           session.oversight.periodicIdleWakeEnabled || session.oversight.pendingAutoWake?.isPeriodic == true
        {
            session.oversight.periodicObservation = session.monitorReadinessChangePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak session] _ in
                    MainActor.assumeIsolated {
                        guard let self, let session, self.sessions[endpoint.tabID] === session else { return }
                        self.agentSessionLinkReconcilePeriodicWake(for: endpoint)
                    }
                }
        }
        // A busy observer cannot start an idle span, but an owned periodic producer still needs
        // eligibility-loss settlement and the continuation handling above.
        if session.oversight.pendingAutoWake?.isPeriodic != true,
           !Self.agentSessionLinkPeriodicWakeSessionIsIdle(session)
        {
            session.oversight.invalidatePeriodicIdleSpan()
            if !session.oversight.periodicIdleWakeEnabled {
                session.oversight.periodicObservation = nil
            }
            return
        }
        guard agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint) else {
            session.oversight.invalidatePeriodicIdleSpan()
            if let attempt = session.oversight.pendingAutoWake,
               attempt.isPeriodic, attempt.phase != .cancelledBeforeDispatch
            { cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost) }
            if !session.oversight.periodicIdleWakeEnabled, session.oversight.pendingAutoWake?.isPeriodic != true {
                session.oversight.periodicObservation = nil
            }
            return
        }
        guard Self.agentSessionLinkPeriodicWakeSessionIsIdle(session) else {
            session.oversight.invalidatePeriodicIdleSpan()
            return
        }
        let clock = session.oversight.snoozeClock
        let baseline = session.oversight.periodicIdleSince ?? clock.now()
        session.oversight.periodicIdleSince = baseline
        let deadline = baseline.advanced(by: .seconds(
            AgentSessionLinkPeriodicWakeInterval.normalized(session.oversight.periodicIdleWakeIntervalSeconds)
        ))
        guard session.oversight.periodicDeadline != deadline else { return }
        session.oversight.periodicDeadlineTask?.cancel()
        let token = UUID()
        session.oversight.periodicDeadline = deadline
        session.oversight.periodicDeadlineToken = token
        session.oversight.periodicDeadlineTask = Task { @MainActor [weak self] in
            do { try await clock.sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled else { return }
            self?.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: deadline)
        }
    }

    func agentSessionLinkPeriodicWakeDeadline(
        endpoint: DomainAgentSessionLinkEndpointIdentity, token: UUID, deadline: ContinuousClock.Instant
    ) {
        guard let session = sessions[endpoint.tabID],
              agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              session.oversight.periodicDeadlineToken == token,
              session.oversight.periodicDeadline == deadline else { return }
        guard session.oversight.snoozeClock.now() >= deadline else {
            session.oversight.periodicDeadline = nil
            agentSessionLinkReconcilePeriodicWake(for: endpoint)
            return
        }
        session.oversight.invalidatePeriodicIdleSpan()
        guard agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint),
              Self.agentSessionLinkPeriodicWakeSessionIsIdle(session),
              session.oversight.pendingAutoWake == nil else { return }
        let attempt = AgentSessionLinkAutoWakeAttempt(
            wakeID: UUID(), observerEndpoint: endpoint,
            queueEpoch: nil, queueRevision: 0, wakeFingerprint: nil,
            admissionBasis: .periodic, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .scheduled, task: nil,
            stopFence: AgentRunStartStopFence(session: session)
        )
        session.oversight.pendingAutoWake = attempt
        agentSessionLinkScheduleAutoWakeReevaluation(wakeID: attempt.wakeID, endpoint: endpoint)
    }

    func agentSessionLinkPeriodicProducerHasSettled(_ session: TabSession) -> Bool {
        guard let attempt = session.oversight.pendingAutoWake, attempt.isPeriodic,
              attempt.periodicStartReturned else { return false }
        // A startup refusal can have no producer, but missing capture never proves an active run
        // harmless. Late ACP startup installs its task even when the reservation was cancelled.
        if attempt.periodicProducerTask == nil, attempt.periodicProducerDispatchID == nil {
            return !session.runState.isActive && !session.terminalCommitInProgress
        }
        guard !session.runState.isActive,
              !session.terminalCommitInProgress,
              session.codexFallbackQueue.isEmpty, session.codexFallbackDispatchInFlight == nil,
              session.codexFallbackPumpTask == nil else { return false }
        return true
    }

    /// Uses the shared reservation, physical hooks and finalizer, but never a waiting continuation.
    func agentSessionLinkRunPeriodicAttempt(_ attempt: AgentSessionLinkAutoWakeAttempt, session: TabSession) async {
        let endpoint = attempt.observerEndpoint
        guard let command = admit(endpoint: endpoint), command.writer.session === session,
              !session.runState.isActive, session.runState != .waitingForUser,
              !session.mcpFollowUpRunPending, !session.hasActiveCodexHookGateOperation,
              agentSessionLinkPeriodicPreparationIsUnblocked(session),
              session.codexFallbackQueue.isEmpty, session.codexFallbackDispatchInFlight == nil,
              let target = makeComposerSubmitTarget(tabID: endpoint.tabID, session: session),
              target.route == .existingAgentSession,
              target.expectedSourceAgentSessionID == endpoint.sessionID
        else {
            cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            return
        }
        let submission = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
        )
        guard let claim = claimComposerSubmitAttempt(submission) else {
            cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            return
        }
        let switchPreparation: ProviderSwitchSendPreparation?
        switch await providerSwitchSendAdmission(
            session: session, input: Self.periodicWakeMessage, skipsAugmentation: true,
            isCurrent: { command.isCurrent && self.composerSubmitClaimIsCurrent(claim)
                && session.oversight.pendingAutoWake?.wakeID == attempt.wakeID
                && (attempt.stopFence?.permitsStart(of: session) ?? true)
            }
        ) {
        case let .success(preparation): switchPreparation = preparation
        case .failure:
            releaseComposerSubmitClaim(claim)
            // A pause can replace the reservation while provider preparation is suspended.
            if session.oversight.pendingAutoWake?.wakeID == attempt.wakeID {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
            }
            return
        }
        guard command.isCurrent, var current = session.oversight.pendingAutoWake,
              current.wakeID == attempt.wakeID, current.phase == .scheduled,
              agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint)
        else {
            releaseComposerSubmitClaim(claim)
            if session.oversight.pendingAutoWake?.wakeID == attempt.wakeID {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            }
            return
        }
        current.phase = .preparingDispatch
        current.periodicComposerAttemptID = submission.id
        session.oversight.pendingAutoWake = current
        _ = await startAgentRun(
            command: command,
            initialMessage: Self.periodicWakeMessage,
            directStartOptions: .periodicWake(wakeID: attempt.wakeID, stopFence: attempt.stopFence),
            providerSwitchPreparation: switchPreparation
        )
        if var current = session.oversight.pendingAutoWake, current.wakeID == attempt.wakeID {
            current.periodicStartReturned = true
            session.oversight.pendingAutoWake = current
        }
        releaseComposerSubmitClaim(claim)
        await agentSessionLinkAwaitPhysicalDispatchSettlement(wakeID: attempt.wakeID, endpoint: endpoint)
    }
}
