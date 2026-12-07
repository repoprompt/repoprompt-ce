import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

// MARK: - Authority-classified run execution hooks

// `AgentModeRunService.Hooks` is the host-supplied callback surface used by the
// run service, the terminal commit barrier, and the provider runners. Each hook
// group below is classified by the authority it belongs to, so the reusable
// execution boundary stays explicit about ownership:
//
// - Canonical lifecycle/durable settlement stays owned by the domain layer
//   (`DomainAgentRunSessionStore`); `TerminalSettlementHooks` only adapts into
//   that authority and must remain exactly-once per run attempt ownership.
// - Presentation is optional. Binding observation, queued-work recovery, and
//   persistence are not optional UI effects: a window-free host must provide
//   their runtime implementations rather than silently dropping durable/user work.
// - `AgentTabSession` remains at broader app-host orchestration
//   hooks because the app is the only adopter today. Terminal settlement does
//   not receive that type: `bindTerminalSession(_:)` partially applies the
//   exact originating object into an `AgentTabSession`-neutral capability value.

extension AgentModeRunService {
    /// Token/usage accounting projection for non-Codex turns.
    ///
    /// Authority: usage accounting (host-side projection of provider activity).
    struct UsageAccountingHooks {
        let estimateRuntimeTokens: (String) -> Int
        let addUserInputTokensToActiveNonCodexTurn: (Int, AgentTabSession) -> Void
        let startNonCodexTurnAccountingIfNeeded: (AgentTabSession, String, _ consumesQueuedEstimate: Bool) -> Void
        let finalizeNonCodexTurnUsage: (AgentTabSession, Int?, Int?, Int?) -> Void
    }

    /// Attachment file lifecycle for one turn (reserve → consume → finalize).
    ///
    /// Authority: persistence/durable turn resources.
    struct AttachmentLifecycleHooks {
        let reserveAttachmentsForTurn: ([AgentFileAttachment], AgentTabSession) -> UUID?
        let markAttachmentsConsumed: (AgentTabSession, UUID?) -> Void
        let stageConsumedAttachmentFilesForDeferredCleanup: ([AgentFileAttachment], AgentTabSession) -> Void
        let consumeDeferredAttachmentCleanup: (AgentTabSession, Bool) -> Void
        let finalizeAttachmentsForTurn: (AgentTabSession, UUID?, DomainAgentRunAttachmentTurnDisposition) -> Void
    }

    /// UI-only callbacks. Never authoritative for run lifecycle decisions.
    ///
    /// Authority: presentation projection.
    struct RunPresentationHooks {
        let setAgentRunActive: (AgentTabSession, Bool) -> Void
        let requestUIRefresh: (AgentTabSession, Bool) -> Void
        let notifyAgentTurnComplete: (AgentTabSession) -> Void
        /// Defaulted so hosts and test doubles that predate failure notifications stay source-compatible.
        var notifyAgentTurnFailed: (AgentTabSession, String?) -> Void = { _, _ in }
    }

    /// Session binding/run-state observation invoked from the central run
    /// execution routing points. Not UI-only: alongside presentation binding
    /// updates, the app host also observes MCP-controlled session state from
    /// this callback, so it is classified as host binding observation rather
    /// than pure presentation.
    ///
    /// Authority: host binding/state observation projection. Never
    /// authoritative for run lifecycle decisions.
    struct RunBindingObservationHooks {
        let updateBindings: (AgentTabSession) -> Void
        let providerResolvedDefaultModel: (_ session: AgentTabSession, _ sourceRowID: UUID, _ previousModel: String, _ ownership: AgentRunOwnership) -> Void
    }

    /// Recovery of queued, undelivered user work when a run settles before
    /// delivery (restoring queued steering text back into the host composer).
    ///
    /// Authority: queued-work recovery projection.
    struct QueuedWorkRecoveryHooks {
        let restoreDraftText: (_ session: AgentTabSession, _ text: String, _ message: String, _ strategy: DraftRestorationStrategy) -> Void
        var isCurrentSessionBinding: @MainActor (AgentTabSession, AgentRunStartStopFence) -> Bool = { session, fence in
            fence.binding == session.persistentSessionBindingIdentity
        }

        /// Withdraws a run's initial user row whose send was refused by route verification before
        /// any provider dispatch, restoring its text to an empty composer (see
        /// `AgentSessionDraftRuntime.restoreRouteRefusedUnsentTurn`). Recovery does not require a composer.
        var restoreRouteRefusedUnsentTurn: @MainActor (
            _ session: AgentTabSession,
            _ userItemID: UUID,
            _ message: String
        ) -> Void = { _, _, _ in }
    }

    /// Host persistence scheduling for session/tab state.
    ///
    /// Authority: persistence projection.
    struct RunPersistenceHooks {
        let scheduleSave: (AgentTabSession) -> Void
    }

    /// Transcript projection of provider stream events and terminal finalization.
    ///
    /// Authority: transcript projection.
    struct TranscriptProjectionHooks {
        let handleHeadlessStreamResult: (AIStreamResult, AgentTabSession, UUID, UUID) async -> Void
        let finalizeStreamingItems: (AgentTabSession) -> Void
        let finalizePendingToolCalls: (AgentTabSession, AgentSessionRunState) -> Void
        let finalizePendingToolCallsWithUpperBound: (AgentTabSession, AgentSessionRunState, Int?) -> Void
        let flushPendingAssistantDelta: (AgentTabSession) -> Void
        let beginClaudeProviderOutputSegment: (AgentTabSession) -> Void
        let clearPendingAssistantDelta: (AgentTabSession) -> Void
    }

    /// Provider-facing input assembly (messages, handoff payloads).
    ///
    /// Authority: provider capability inputs.
    struct ProviderInputAssemblyHooks {
        let buildHeadlessAgentMessage: (AgentTabSession, String, UUID, [AgentFileAttachment]) -> AgentMessage
        /// Augment queued steering text with skill context, tagged files, and attachment rendering before submit.
        let augmentUserMessageForProviderSend: (
            _ text: String,
            _ attachments: [AgentFileAttachment],
            _ taggedFileAttachments: [AgentTaggedFileAttachment],
            _ session: AgentTabSession?,
            _ skipsSlashExpansion: Bool,
            _ isCurrent: @escaping @MainActor () -> Bool
        ) async -> AgentSessionProviderInputRuntime.ProviderMessage
        var recordTaggedFileFailures: ([AgentSessionProviderInputRuntime.ExplicitFileFailure], AgentTabSession) -> Void = { _, _ in }
        /// False refuses a fresh-session fallback whose recovery context was superseded or unavailable.
        let stageResumeRecoveryHandoffIfNeeded: (_ session: AgentTabSession) async -> Bool
        /// Prepends a staged handoff payload to provider-facing text.
        let prependPendingHandoffIfNeeded: (_ text: String, _ session: AgentTabSession) -> String
        /// Records whether a staged handoff payload was accepted by the provider send attempt.
        let recordPendingHandoffSendOutcome: (_ session: AgentTabSession, _ didSend: Bool) -> Void
        /// Reserves the cross-window oversight supplement owed to one logical outbound dispatch.
        ///
        /// Runners call this immediately before the physical provider send, never at enqueue time: a
        /// queued or requeued turn must render the membership revision and coalesced passive batch
        /// current when it actually dispatches. The typed outcome distinguishes “nothing owed” from
        /// the hard refusal required when an auto-wake exists only to carry an unavailable lane batch.
        let claimAgentSessionLinkPrompt: (
            AgentTabSession,
            AgentSessionLinkPromptDispatchID
        ) -> AgentSessionLinkPromptClaimOutcome
        /// Acquires the physical provider boundary. Returns false when a prepared auto-wake lost
        /// ownership before the transport call; ordinary dispatches always pass through.
        let acquireAgentSessionLinkPhysicalDispatch: (
            AgentTabSession,
            AgentSessionLinkPromptDispatchID
        ) -> Bool
        /// Settles a prepared auto-wake after a definite final exit before the transport call.
        let recordAgentSessionLinkPhysicalDispatchNotAttempted: (
            AgentTabSession,
            AgentSessionLinkPromptDispatchID
        ) -> Void
        /// Records a transport failure after the physical boundary but before acceptance.
        let recordAgentSessionLinkPhysicalDispatchFailure: (
            AgentTabSession,
            AgentSessionLinkPromptDispatchID
        ) -> Void
        /// Acknowledges whichever opaque membership/passive components the provider accepted; their
        /// respective owners settle them behind this one runner-neutral call.
        let acceptAgentSessionLinkPrompt: (AgentTabSession, AgentSessionLinkDispatchContext?, AgentSessionLinkOutboundPromptClaim?) -> Void

        var recoverUnwrittenProviderSwitch: @MainActor (AgentTabSession, AgentSessionLinkPromptDispatchID) async -> Void = { _, _ in }

        var proveAgentSessionLinkProviderInput: @MainActor (AgentTabSession, AgentSessionLinkOutboundPromptClaim?) async -> AgentSessionLinkProviderInputRelease.Proof = { _, claim in
            await AgentSessionLinkProviderInputRelease.prove(claim) { _ in false }
        }

        var handoffAgentSessionLinkProviderInput: @MainActor (AgentTabSession, AgentSessionLinkPromptDispatchID, AgentSessionLinkOutboundPromptClaim?, AgentSessionLinkProviderInputRelease.Proof) -> AgentSessionLinkProviderInputRelease.ReleasedDispatchContext = { _, _, claim, proof in
            AgentSessionLinkProviderInputRelease.handoff(original: claim, proof: proof, current: { claim.map(AgentSessionLinkPromptClaimOutcome.claimed) ?? .nothingOwed }, isPending: { _ in false }, consume: { _ in false })
        }

        /// Attaches the cross-window oversight supplement to an already-built provider message.
        ///
        /// Applied after history, handoff, attachment, workflow, and file-map composition, so the
        /// supplement remains the final RepoPrompt envelope. Every runner must also consult
        /// `mustAbortDispatch` before transport; this shared seam prevents one provider family from
        /// accidentally sending an auto-wake whose required lane batch was unavailable.
        @MainActor
        func decoratedAgentMessage(
            _ message: AgentMessage,
            session: AgentTabSession,
            dispatchID: AgentSessionLinkPromptDispatchID
        ) -> AgentSessionLinkDecoratedAgentMessage {
            let captured = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatchID)
            let outcome = claimAgentSessionLinkPrompt(session, dispatchID)
            return AgentSessionLinkDecoratedAgentMessage(
                quietMarkerProducerLifetime: session.retainQuietMarkerProducer(for: outcome.claim),
                dispatchContext: captured,
                message: AgentSessionLinkPromptComposer.decorated(message, with: outcome.claim),
                claim: outcome.claim,
                mustAbortDispatch: outcome.mustAbortDispatch
            )
        }
    }

    /// One composed provider message plus what the caller owes and may do with it.
    ///
    /// Named for the same reason its text-shaped sibling is: a tuple would let a call site keep
    /// compiling while silently ignoring the abort.
    struct AgentSessionLinkDecoratedAgentMessage {
        var quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime?
        var dispatchContext: AgentSessionLinkDispatchContext?
        let message: AgentMessage
        let claim: AgentSessionLinkOutboundPromptClaim?
        /// The dispatch required a lane batch it could not be given. Make no physical provider call.
        let mustAbortDispatch: Bool
    }

    /// Cancellation of pending approvals/questions/reviews when a run settles.
    ///
    /// Authority: approval/interaction brokerage.
    struct RunInteractionHooks {
        let cancelPendingQuestion: (AgentTabSession) -> Void
        let cancelPendingApproval: (AgentTabSession) -> Void
        let cancelPendingApplyEditsReview: (AgentTabSession, String) -> Void
        let cancelPendingWorktreeMergeReview: (AgentTabSession, String) -> Void
        var drainPendingEffects: (AgentTabSession) async -> Void = { _ in }
    }

    /// Adapter into the canonical durable terminal settlement authority
    /// (`DomainAgentRunSessionStore` behind the host's publication surface).
    ///
    /// Authority: canonical lifecycle command/event adaptation. The terminal
    /// commit barrier drives these exactly once per settled run attempt.
    struct TerminalSettlementHooks {
        let prepareTerminalPublication: (AgentTabSession) -> Void
        let makeTerminalPublicationEnvelope: (
            AgentTabSession,
            AgentRunOwnership,
            AgentSessionRunState,
            UUID?,
            DomainAgentRunSnapshot.FailureReason?
        ) -> AgentRunTerminalPublicationEnvelope?
        let publishTerminalCommit: (
            AgentTabSession,
            AgentRunTerminalCommitRevision,
            AgentRunEpochTransitionKind?
        ) async -> AgentRunTerminalPublicationResult
        var onSelfCompactTerminalSettled: @MainActor (
            AgentTabSession,
            AgentRunTerminalCommitRevision,
            AgentRunTerminalPublicationResult,
            @escaping @MainActor () -> Bool
        ) -> Void = { _, _, _, _ in }
    }

    /// Continuation of a settled or steered run (follow-up starts, MCP wakes).
    ///
    /// Authority: lifecycle command issuance back into the host.
    struct RunContinuationHooks {
        let startFollowUpRun: (AgentTabSession, AgentTabSession.PendingInstruction) -> Void
        let startTypedACPFollowUpRun: (AgentTabSession, AgentTabSession.PendingInstruction) -> Void
        /// Wakes MCP waiters once a steering instruction has actually been delivered to the provider.
        let signalMCPInstructionDelivered: (_ session: AgentTabSession) async -> Void
    }

    /// Composite host callback surface for run execution, grouped by authority.
    struct Hooks {
        let usage: UsageAccountingHooks
        let attachments: AttachmentLifecycleHooks
        let presentation: RunPresentationHooks
        let bindingObservation: RunBindingObservationHooks
        let queuedWorkRecovery: QueuedWorkRecoveryHooks
        let persistence: RunPersistenceHooks
        let transcript: TranscriptProjectionHooks
        let providerInput: ProviderInputAssemblyHooks
        let interactions: RunInteractionHooks
        let terminalSettlement: TerminalSettlementHooks
        let continuation: RunContinuationHooks
        /// Host-owned synchronous deferred-work cleanup, before the terminal shortcut.
        /// Returns the exact withdrawn provider cleanup for teardown-completed cancellation.
        var prepareForCancellation: (
            AgentTabSession, DomainAgentRunCancellationIntent, AgentModeRunService.CancellationOrigin
        ) -> (@MainActor () async -> Void)? = { _, _, _ in nil }
        var oracleCancellationDrain: (AgentTabSession) -> Task<Void, Never>? = { _ in nil }
    }
}

// MARK: - Exact session partial application for terminal settlement

extension AgentModeRunService.Hooks {
    @MainActor
    func prepareNonCodexTurnInputs(
        session: AgentTabSession,
        attachments turnAttachments: [AgentFileAttachment],
        initialUserMessage: String,
        initialMessageForRun: String,
        consumesQueuedEstimate: Bool = true
    ) -> UUID? {
        let reservationID = attachments.reserveAttachmentsForTurn(turnAttachments, session)
        if consumesQueuedEstimate, initialMessageForRun != initialUserMessage,
           !session.pendingNonCodexUserInputTokenQueue.isEmpty
        {
            session.pendingNonCodexUserInputTokenQueue[0] = usage.estimateRuntimeTokens(initialMessageForRun)
        }
        usage.startNonCodexTurnAccountingIfNeeded(session, initialMessageForRun, consumesQueuedEstimate)
        return reservationID
    }

    @MainActor
    func commitAcquireFailure(
        session: AgentTabSession,
        outcome: MCPBootstrapLeaseAcquireFailureOutcome,
        runID: UUID,
        ownership: AgentRunOwnership,
        attachmentReservationID: UUID?,
        source: String,
        supportsFollowUp: Bool,
        barrier: AgentRunTerminalCommitBarrier,
        prepareProviderState: @escaping () -> (@MainActor () async -> Void)? = { nil }
    ) async {
        // Acquisition and provider-specific receipt checks stay at the calling boundary.
        await barrier.commit(.init(
            binding: bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: outcome.terminalState,
            source: source,
            errorText: outcome.errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: supportsFollowUp,
            notifyTurnComplete: false,
            prepareProviderState: prepareProviderState
        ))
    }

    /// Binds the terminal settlement surface to the exact originating object.
    ///
    /// This is the app-host composition edge: the returned value retains that
    /// object directly and never re-resolves it through the tab dictionary.
    @MainActor
    func bindTerminalSession(
        _ session: AgentTabSession
    ) -> AgentRunTerminalSessionBinding {
        let tabID = session.tabID
        let successorFence = AgentRunStartStopFence(session: session)
        #if DEBUG
            let observationFlush = session.test_flushQuietToolObservations
            let observationCheck = session.test_quietToolObservationsAreComplete
        #else
            let observationFlush: (@MainActor () async -> Bool)? = nil
            let observationCheck: @MainActor () -> Bool = { true }
        #endif
        return AgentRunTerminalSessionBinding(
            tabID: tabID,
            lifecycle: session.runLifecycle,
            hooks: .init(
                flushQuietToolObservations: observationFlush,
                quietToolObservationsAreComplete: observationCheck,
                sealQuietCheckIn: { owner, state, normal, successor in
                    session.sealQuietCheckIn(owner: owner, terminalState: state, normal: normal, hasSuccessor: successor)
                },
                flushPendingAssistantDelta: {
                    transcript.flushPendingAssistantDelta(session)
                },
                finalizeStreamingItems: {
                    transcript.finalizeStreamingItems(session)
                },
                finalizePendingToolCalls: { terminalState in
                    transcript.finalizePendingToolCalls(session, terminalState)
                },
                finalizeNonCodexTurnUsage: {
                    usage.finalizeNonCodexTurnUsage(session, nil, nil, nil)
                },
                cancelPendingInteractions: { reviewReason in
                    if session.hasOwnPendingQuietInteraction { session.noteAcceptedTaskInput() }
                    interactions.cancelPendingQuestion(session)
                    interactions.cancelPendingApproval(session)
                    interactions.cancelPendingApplyEditsReview(session, reviewReason)
                    interactions.cancelPendingWorktreeMergeReview(session, reviewReason)
                },
                finalizeAttachments: { reservationID, disposition in
                    attachments.finalizeAttachmentsForTurn(session, reservationID, disposition)
                },
                setAgentRunInactive: {
                    presentation.setAgentRunActive(session, false)
                },
                prepareTerminalPublication: {
                    terminalSettlement.prepareTerminalPublication(session)
                },
                makeTerminalPublicationEnvelope: { ownership, terminalState, expectedRunID, failureReason in
                    terminalSettlement.makeTerminalPublicationEnvelope(
                        session,
                        ownership,
                        terminalState,
                        expectedRunID,
                        failureReason
                    )
                },
                updateBindings: {
                    bindingObservation.updateBindings(session)
                },
                notifyAgentTurnComplete: {
                    presentation.notifyAgentTurnComplete(session)
                },
                notifyAgentTurnFailed: { errorText in
                    presentation.notifyAgentTurnFailed(session, errorText)
                },
                scheduleSave: {
                    persistence.scheduleSave(session)
                },
                publishTerminalCommit: { revision, successorKind in
                    await interactions.drainPendingEffects(session)
                    return await terminalSettlement.publishTerminalCommit(
                        session,
                        revision,
                        successorKind
                    )
                },
                permitsTerminalSuccessor: { revision, result in
                    queuedWorkRecovery.isCurrentSessionBinding(session, successorFence)
                        && successorFence.permitsTerminalSuccessor(of: session, revision: revision, publication: result)
                },
                startFollowUpRun: { instruction in
                    continuation.startFollowUpRun(session, instruction)
                },
                onSelfCompactTerminalSettled: { revision, result, teardownSettled in
                    terminalSettlement.onSelfCompactTerminalSettled(
                        session, revision, result, teardownSettled
                    )
                }
            ),
            validatesOwnership: { ownership, expectedRunID in
                session.isCurrentRunAttemptForCurrentBinding(
                    ownership,
                    expectedRunID: expectedRunID
                )
            },
            providerDrainGeneration: {
                session.providerTerminalDrainGeneration
            },
            terminalTurnID: {
                session.items.last(where: { $0.kind == .user })?.id
            },
            queuedFollowUp: {
                session.pendingInstructions.first?.providerText
            },
            setFollowUpPending: { pending in
                session.mcpFollowUpRunPending = pending
            },
            removeFirstQueuedFollowUp: {
                guard !session.pendingInstructions.isEmpty else { return nil }
                return session.pendingInstructions.removeFirst()
            },
            appendError: { errorText in
                session.appendItem(
                    AgentChatItem.error(
                        errorText,
                        sequenceIndex: session.nextSequenceIndex
                    )
                )
            },
            finishActiveState: { ownership, terminalState, source in
                session.agentTask = nil
                session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
                session.setRunningStatus(nil, source: nil)
                session.waitingPrompt = nil
                session.runState = terminalState
                _ = session.endRunAttempt(ifCurrent: ownership, source: source)
            },
            retainProcessRunIdentity: { runID, terminalTurnID in
                AgentModeProcessRunIdentity.retainProcessRunID(
                    runID,
                    inTranscriptTurnID: terminalTurnID,
                    for: session
                )
            },
            sourceItemsRevision: {
                session.sourceItemsRevision
            },
            assistantDeltaFlushGeneration: {
                session.assistantDeltaFlushGeneration
            },
            latestFailureText: {
                AgentTranscriptIO.latestErrorText(
                    from: session.transcript,
                    latestTurnOnly: true
                ) ?? AgentTranscriptIO.latestErrorText(
                    from: session.transcript,
                    latestTurnOnly: false
                )
            }
        )
    }
}

@MainActor
extension OracleBackgroundAwareness {
    func reserve(session: AgentTabSession, providerID: ObjectIdentifier?, registry: OracleBackgroundInvocationRegistry? = nil) -> Reservation? {
        guard let owner = session.oracleBackgroundOwner, let runID = session.runID,
              owner.binding == session.persistentSessionBindingIdentity,
              !session.bindingTransitionInProgress else { return nil }
        let registry = registry ?? OracleBackgroundInvocationRegistry.shared
        return reserve(owner: owner, runID: runID, providerID: providerID, registry: registry)
    }
}
