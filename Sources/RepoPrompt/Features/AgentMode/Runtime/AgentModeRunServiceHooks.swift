import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

// MARK: - Authority-classified run execution hooks

extension AgentModeRunService {
    typealias UsageAccountingHooks = AgentRunUsageAccountingHooks
    typealias AttachmentLifecycleHooks = AgentRunAttachmentLifecycleHooks
    typealias RunPresentationHooks = AgentRunPresentationHooks
    typealias RunBindingObservationHooks = AgentRunBindingObservationHooks
    typealias QueuedWorkRecoveryHooks = AgentQueuedWorkRecoveryHooks
    typealias RunPersistenceHooks = AgentRunPersistenceHooks
    typealias TranscriptProjectionHooks = AgentRunTranscriptProjectionHooks
    typealias AgentSessionLinkDecoratedAgentMessage = RepoPromptAgentRuntime.AgentSessionLinkDecoratedAgentMessage
    typealias RunInteractionHooks = AgentRunInteractionHooks
    typealias TerminalSettlementHooks = AgentRunTerminalSettlementHooks
    typealias RunContinuationHooks = AgentRunContinuationHooks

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

        var core: AgentRunCoreHooks {
            AgentRunCoreHooks(
                usage: usage,
                attachments: attachments,
                presentation: presentation,
                bindingObservation: bindingObservation,
                queuedWorkRecovery: queuedWorkRecovery,
                persistence: persistence,
                transcript: transcript,
                interactions: interactions,
                terminalSettlement: terminalSettlement,
                continuation: continuation
            )
        }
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
        core.prepareNonCodexTurnInputs(
            session: session,
            attachments: turnAttachments,
            initialUserMessage: initialUserMessage,
            initialMessageForRun: initialMessageForRun,
            consumesQueuedEstimate: consumesQueuedEstimate
        )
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
        await core.commitAcquireFailure(
            session: session,
            outcome: outcome,
            runID: runID,
            ownership: ownership,
            attachmentReservationID: attachmentReservationID,
            source: source,
            supportsFollowUp: supportsFollowUp,
            barrier: barrier,
            prepareProviderState: prepareProviderState
        )
    }

    @MainActor
    func bindTerminalSession(
        _ session: AgentTabSession
    ) -> AgentRunTerminalSessionBinding {
        core.bindTerminalSession(session)
    }
}
