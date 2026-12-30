import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@MainActor
final class HeadlessAgentModeRunner {
    private let hooks: AgentModeRunService.Hooks
    private let terminalCommitBarrier: AgentRunTerminalCommitBarrier

    init(
        hooks: AgentModeRunService.Hooks,
        terminalCommitBarrier: AgentRunTerminalCommitBarrier
    ) {
        self.hooks = hooks
        self.terminalCommitBarrier = terminalCommitBarrier
    }

    func prepareRun(
        tabID: UUID,
        session: AgentTabSession,
        providerLaunchInput: AgentProviderLaunchInput? = nil,
        initialUserMessage: String,
        initialMessageForRun: String,
        attachments: [AgentFileAttachment],
        makeLease: (_ runID: UUID) -> MCPBootstrapLease,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        localComposerCandidate: UUID? = nil
    ) async -> AgentRunResourceRequest? {
        var candidateTransferred = false
        defer {
            if !candidateTransferred { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
        }
        guard stopFence?.permitsStart(of: session) ?? true,
              await providerLaunchInput?.validate(for: session) ?? true,
              stopFence?.permitsStart(of: session) ?? true,
              providerLaunchInput?.isCurrent(for: session) != false
        else { return nil }
        let attachmentReservationID = hooks.prepareNonCodexTurnInputs(
            session: session, attachments: attachments,
            initialUserMessage: initialUserMessage, initialMessageForRun: initialMessageForRun
        )

        let runID = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        let lease = makeLease(runID)

        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()

        guard stopFence?.permitsStart(of: session) ?? true else {
            Task { await lease.cancelAndCleanup() }
            return nil
        }
        let binding = session.currentRestorationBindingToken
        let ownership = session.beginRunAttempt(source: "headless")
        startOutcome?.recordNewAttempt(ownership)
        session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .preparingRuntime)
        session.runningStatusText = nil
        session.runningStatusSource = nil
        session.runState = .running
        hooks.presentation.setAgentRunActive(session, true)
        hooks.bindingObservation.updateBindings(session)

        guard session.selectedAgent != .codexExec else {
            await terminalCommitBarrier.commit(.init(
                binding: hooks.bindTerminalSession(session),
                ownership: ownership,
                expectedRunID: runID,
                terminalState: .failed,
                source: "headless.invalidRoute",
                errorText: "Internal routing error: Codex native run attempted to use headless provider path.",
                attachmentReservationID: attachmentReservationID,
                attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: true,
                supportsFollowUp: false,
                notifyTurnComplete: false,
                prepareProviderState: {
                    session.provider = nil
                    session.clearRunID(ifCurrent: runID)
                    return nil
                }
            ))
            return nil
        }

        let stillCurrent = {
            session.currentRestorationBindingToken == binding && session.activeRunOwnership == ownership
                && session.runID == runID && session.runState.isActive
                && (stopFence?.permitsStart(of: session) ?? true)
                && providerLaunchInput?.isCurrent(for: session) != false
        }
        let refuse: () async -> Void = { [self] in
            session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
            if session.currentRestorationBindingToken == binding,
               session.activeRunOwnership == ownership, session.runID == runID, session.runState.isActive
            {
                await terminalCommitBarrier.commit(.init(
                    binding: hooks.bindTerminalSession(session), ownership: ownership, expectedRunID: runID,
                    terminalState: .cancelled, source: "headless.constructionRefused",
                    attachmentReservationID: attachmentReservationID, attachmentDisposition: .deleteFiles,
                    finalizeNonCodexUsage: true, supportsFollowUp: false, notifyTurnComplete: false,
                    prepareProviderState: {
                        session.clearRunID(ifCurrent: runID)
                        return nil
                    }
                ))
            }
            await lease.cancelAndCleanup()
        }
        candidateTransferred = true
        return .headless(
            agent: session.selectedAgent,
            model: session.selectedModelRaw == AgentModel.defaultModel.rawValue ? nil : session.selectedModelRaw,
            preparation: AgentRunResourcePreparation(
                isCurrent: stillCurrent,
                refused: refuse,
                receive: { [self] provider in
                    guard stillCurrent() else {
                        await provider.dispose()
                        await refuse()
                        return nil
                    }
                    installProvider(
                        provider, session: session, runID: runID, ownership: ownership,
                        initialMessageForRun: initialMessageForRun, attachments: attachments,
                        attachmentReservationID: attachmentReservationID, lease: lease,
                        providerLaunchInput: providerLaunchInput, startupIsCurrent: stillCurrent,
                        localComposerCandidate: localComposerCandidate
                    )
                    startOutcome?.recordAccepted()
                    return nil
                }
            )
        )
    }

    private func installProvider(
        _ provider: HeadlessAgentProvider,
        session: AgentTabSession,
        runID: UUID,
        ownership: AgentRunOwnership,
        initialMessageForRun: String,
        attachments: [AgentFileAttachment],
        attachmentReservationID: UUID?,
        lease: MCPBootstrapLease,
        providerLaunchInput: AgentProviderLaunchInput?,
        startupIsCurrent: @escaping @MainActor () -> Bool,
        localComposerCandidate: UUID?
    ) {
        let runAttemptID = ownership.attemptID
        session.provider = provider
        session.installRunAttemptTerminalResources(ownership: ownership) { terminalState in
            session.provider = nil
            session.clearRunID(ifCurrent: runID)
            return {
                switch terminalState {
                case .failed:
                    await lease.failAndRelease()
                case .cancelled:
                    await lease.cancelAndCleanup()
                default:
                    break
                }
                await provider.dispose()
                await lease.finishOwnedProviderRouting()
            }
        }

        session.agentTask = Task { [weak self, weak session] in
            guard let session else { return }
            defer { session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained) }
            guard let self else { return }
            await withTaskCancellationHandler {
                var acquired = await lease.acquire()
                if acquired, await providerLaunchInput?.validate(for: session) == false {
                    await lease.cancelAndCleanup()
                    acquired = false
                }
                guard acquired else {
                    await self.handleAcquireFailure(
                        session: session,
                        lease: lease,
                        runID: runID,
                        ownership: ownership,
                        attachmentReservationID: attachmentReservationID,
                        providerLaunchInput: providerLaunchInput
                    )
                    return
                }

                // Undecorated: the oversight supplement is attached inside `executeHeadlessRun`,
                // after the lease's provider-initialization hop, because that hop is a suspension
                // during which link membership can change.
                let agentMessage = self.hooks.providerInput.buildHeadlessAgentMessage(
                    session,
                    initialMessageForRun,
                    runID,
                    attachments
                )
                await self.executeHeadlessRun(
                    session: session,
                    provider: provider,
                    initialMessage: agentMessage,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    ownership: ownership,
                    attachments: attachments,
                    attachmentReservationID: attachmentReservationID,
                    lease: lease,
                    providerLaunchInput: providerLaunchInput, startupIsCurrent: startupIsCurrent,
                    localComposerCandidate: localComposerCandidate
                )
            } onCancel: {}
        }
    }

    private func handleAcquireFailure(
        session: AgentTabSession,
        lease: MCPBootstrapLease,
        runID: UUID,
        ownership: AgentRunOwnership,
        attachmentReservationID: UUID?,
        providerLaunchInput: AgentProviderLaunchInput?
    ) async {
        let outcome = await lease.acquireFailureOutcome
        guard providerLaunchInput?.origin.writer.ownsPersistentClaim != false else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        await hooks.commitAcquireFailure(
            session: session, outcome: outcome, runID: runID, ownership: ownership,
            attachmentReservationID: attachmentReservationID,
            source: "headless.acquireFailure", supportsFollowUp: false,
            barrier: terminalCommitBarrier,
            prepareProviderState: {
                session.provider = nil
                session.clearRunID(ifCurrent: runID)
                return nil
            }
        )
    }

    private func executeHeadlessRun(
        session: AgentTabSession,
        provider: HeadlessAgentProvider,
        initialMessage: AgentMessage,
        runID: UUID,
        runAttemptID: UUID,
        ownership: AgentRunOwnership,
        attachments: [AgentFileAttachment],
        attachmentReservationID: UUID?,
        lease: MCPBootstrapLease,
        providerLaunchInput: AgentProviderLaunchInput?,
        startupIsCurrent: @escaping @MainActor () -> Bool,
        localComposerCandidate: UUID?
    ) async {
        let isPeriodic = session.oversight.pendingAutoWake?.isPeriodic == true
        var providerInitializationCompleted = false
        let report = await DomainAgentRunExecutionCore.execute(
            failureText: { "Agent failed: \($0.localizedDescription)" }
        ) {
            await lease.providerInitializationStarted(provider: session.selectedAgent.rawValue)
            guard providerLaunchInput?.origin.writer.ownsPersistentClaim != false else { return .superseded }
            guard startupIsCurrent() else { throw CancellationError() }
            // Composed here, after the lease hop and immediately before stream creation: that hop is
            // a suspension, so reading membership any earlier could dispatch inventory the user has
            // already changed. This is the last point before the provider sees the turn.
            let monitoring = hooks.providerInput.decoratedAgentMessage(
                initialMessage,
                session: session,
                dispatchID: .headlessRun(runID: runID)
            )
            // A dispatch that exists only to carry a lane batch has nothing to say without it, so it
            // is retracted here rather than sent empty. Cancellation is the quiet terminal: no
            // provider call, no error row, and the batch stays owed to a later dispatch.
            guard !monitoring.mustAbortDispatch else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(
                    session,
                    .headlessRun(runID: runID)
                )
                throw CancellationError()
            }
            let resourcesCurrent = await providerLaunchInput?.validate(for: session) ?? true
            guard providerLaunchInput?.origin.writer.ownsPersistentClaim != false else { return .superseded }
            guard resourcesCurrent, !Task.isCancelled, session.isCurrentRunAttempt(ownership, expectedRunID: runID),
                  startupIsCurrent(), providerLaunchInput?.isCurrent(for: session) != false
            else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, .headlessRun(runID: runID))
                throw CancellationError()
            }
            let proof = await hooks.providerInput.proveAgentSessionLinkProviderInput(session, monitoring.claim)
            guard providerLaunchInput?.origin.writer.ownsPersistentClaim != false else { return .superseded }
            guard !Task.isCancelled, session.isCurrentRunAttempt(ownership, expectedRunID: runID),
                  startupIsCurrent(), providerLaunchInput?.isCurrent(for: session) != false
            else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(session, .headlessRun(runID: runID))
                throw CancellationError()
            }
            guard hooks.providerInput.acquireAgentSessionLinkPhysicalDispatch(
                session,
                .headlessRun(runID: runID)
            ) else {
                hooks.providerInput.recordAgentSessionLinkPhysicalDispatchNotAttempted(
                    session,
                    .headlessRun(runID: runID)
                )
                throw CancellationError()
            }
            let released = hooks.providerInput.handoffAgentSessionLinkProviderInput(session, .headlessRun(runID: runID), monitoring.claim, proof)
            guard !released.mustAbortDispatch else { throw CancellationError() }
            let oracle = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(lease))
            defer { session.oracleBackgroundAwareness.release(oracle) }
            let outbound = released.message(initialMessage)
            let stream = try await provider.streamAgentMessage(oracle?.decorating(outbound) ?? outbound, runID: runID)
            session.oracleBackgroundAwareness.accept(oracle)
            // Successful stream creation is the acceptance signal for every headless provider,
            // including Claude headless. A throwing creation leaves the claim pending for the retry.
            hooks.providerInput.acceptAgentSessionLinkPrompt(session, monitoring.dispatchContext, released.claim)
            session.settleLocalComposerOrigin(localComposerCandidate, disposition: .retained)
            providerInitializationCompleted = true
            await lease.providerInitializationCompleted(provider: session.selectedAgent.rawValue, outcome: "ready")
            if !isPeriodic { hooks.providerInput.recordPendingHandoffSendOutcome(session, true) }
            hooks.attachments.stageConsumedAttachmentFilesForDeferredCleanup(attachments, session)
            hooks.attachments.markAttachmentsConsumed(session, attachmentReservationID)
            _ = await lease.releaseWhenRouted()
            if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
                session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .running)
            }

            let coalescedResults = AgentStreamEventCoalescer.throwingBatches(
                of: stream,
                merge: { @Sendable previous, next in AgentStreamEventCoalescer.mergeAIStreamResult(&previous, next) }
            )
            streamLoop: for try await batch in coalescedResults {
                for result in batch {
                    guard !Task.isCancelled else { break streamLoop }
                    guard session.isCurrentRunAttempt(ownership, expectedRunID: runID) else {
                        return .superseded
                    }
                    session.recordRunProgress(ownership: ownership, kind: .providerEvent, stage: .running)
                    await hooks.transcript.handleHeadlessStreamResult(result, session, runID, runAttemptID)
                }
            }

            guard session.runID == runID,
                  session.activeRunAttemptID == runAttemptID
            else {
                return .superseded
            }
            try Task.checkCancellation()
            return .completed(assistantText: nil)
        }

        guard case let .terminal(outcome) = report.result,
              providerLaunchInput?.origin.writer.ownsPersistentClaim != false else { return }
        if !providerInitializationCompleted {
            hooks.providerInput.recordAgentSessionLinkPhysicalDispatchFailure(
                session,
                .headlessRun(runID: runID)
            )
        }
        let terminalState: AgentSessionRunState
        let source: String
        let notifyTurnComplete: Bool
        let errorText: String?
        switch outcome.kind {
        case .completed:
            terminalState = .completed
            source = "headless.completed"
            notifyTurnComplete = true
            errorText = nil
        case .cancelled:
            if !providerInitializationCompleted {
                await lease.providerInitializationCompleted(provider: session.selectedAgent.rawValue, outcome: "cancelled")
            }
            if !isPeriodic { hooks.providerInput.recordPendingHandoffSendOutcome(session, false) }
            terminalState = .cancelled
            source = "headless.cancelled"
            notifyTurnComplete = false
            errorText = nil
        case .failed:
            if !providerInitializationCompleted {
                await lease.providerInitializationCompleted(provider: session.selectedAgent.rawValue, outcome: "failed")
            }
            if !isPeriodic { hooks.providerInput.recordPendingHandoffSendOutcome(session, false) }
            terminalState = .failed
            source = "headless.failed"
            notifyTurnComplete = false
            errorText = outcome.assistantText
        }

        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: terminalState,
            source: source,
            errorText: errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: false,
            notifyTurnComplete: notifyTurnComplete,
            prepareProviderState: {
                session.provider = nil
                session.clearRunID(ifCurrent: runID)
                return nil
            }
        ))
    }
}
