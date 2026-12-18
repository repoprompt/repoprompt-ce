import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Acquiring the headless agent connection gate exceeded its deadline (see #419).
///
/// Deliberately distinct from `CancellationError` so a provisioning timeout is not
/// misclassified as an intentional cancel by `catch is CancellationError` branches
/// (e.g. the `agent_run` start path). Callers that fail fast on cancellation should
/// keep treating `CancellationError` as a cancel and surface this as a retryable error.
package struct HeadlessAgentConnectionAcquireTimeoutError: Error, CustomStringConvertible, LocalizedError {
    private static let message = "Timed out waiting to acquire the headless agent connection gate. Another agent start may still be in progress; please retry."

    package init() {}

    package var description: String {
        Self.message
    }

    /// Surfaced via `error.localizedDescription` by callers that finalize the run as failed.
    package var errorDescription: String? {
        Self.message
    }
}

/// Terminal outcome an Agent Mode runner commits when `MCPBootstrapLease.acquire()` returns `false`.
///
/// A gate deadline is a retryable failure the user must see; every other acquire failure
/// (cancellation, release, enabler or routing failure) remains an intentional cancel.
package struct MCPBootstrapLeaseAcquireFailureOutcome: Equatable {
    package let terminalState: AgentSessionRunState
    package let errorText: String?

    package init(timedOut: Bool) {
        if timedOut {
            terminalState = .failed
            errorText = HeadlessAgentConnectionAcquireTimeoutError().localizedDescription
        } else {
            terminalState = .cancelled
            errorText = nil
        }
    }
}

package extension AgentSessionRunState {
    var isTerminalForCommit: Bool {
        self == .completed || self == .cancelled || self == .failed
    }

    /// MCP snapshot status equivalent of a committed terminal run state.
    var mcpTerminalSnapshotStatus: DomainAgentRunSnapshot.Status? {
        switch self {
        case .completed: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        case .idle, .running, .waitingForUser, .waitingForQuestion, .waitingForApproval: nil
        }
    }
}

/// Who asked for a cancellation. Only an explicit user or managed Stop withdraws queued
/// cross-session work, retracts auto-wake, or invalidates queued inbound sends; internal
/// lifecycle cancellations (instruction timeout, attachment restart, teardown) do not.
package enum AgentRunCancellationOrigin: Equatable {
    case explicitStop
    case internalLifecycle
}

// MARK: - Authority-classified run execution hooks

/// Token/usage accounting projection for non-Codex turns.
///
/// Authority: usage accounting (host-side projection of provider activity).
package struct AgentRunUsageAccountingHooks {
    package let estimateRuntimeTokens: (String) -> Int
    package let addUserInputTokensToActiveNonCodexTurn: (Int, AgentTabSession) -> Void
    package let startNonCodexTurnAccountingIfNeeded: (AgentTabSession, String, _ consumesQueuedEstimate: Bool) -> Void
    package let finalizeNonCodexTurnUsage: (AgentTabSession, Int?, Int?, Int?) -> Void

    package init(
        estimateRuntimeTokens: @escaping (String) -> Int,
        addUserInputTokensToActiveNonCodexTurn: @escaping (Int, AgentTabSession) -> Void,
        startNonCodexTurnAccountingIfNeeded: @escaping (AgentTabSession, String, Bool) -> Void,
        finalizeNonCodexTurnUsage: @escaping (AgentTabSession, Int?, Int?, Int?) -> Void
    ) {
        self.estimateRuntimeTokens = estimateRuntimeTokens
        self.addUserInputTokensToActiveNonCodexTurn = addUserInputTokensToActiveNonCodexTurn
        self.startNonCodexTurnAccountingIfNeeded = startNonCodexTurnAccountingIfNeeded
        self.finalizeNonCodexTurnUsage = finalizeNonCodexTurnUsage
    }
}

/// Attachment file lifecycle for one turn (reserve → consume → finalize).
///
/// Authority: persistence/durable turn resources.
package struct AgentRunAttachmentLifecycleHooks {
    package let reserveAttachmentsForTurn: ([AgentFileAttachment], AgentTabSession) -> UUID?
    package let markAttachmentsConsumed: (AgentTabSession, UUID?) -> Void
    package let stageConsumedAttachmentFilesForDeferredCleanup: ([AgentFileAttachment], AgentTabSession) -> Void
    package let consumeDeferredAttachmentCleanup: (AgentTabSession, Bool) -> Void
    package let finalizeAttachmentsForTurn: (AgentTabSession, UUID?, DomainAgentRunAttachmentTurnDisposition) -> Void

    package init(
        reserveAttachmentsForTurn: @escaping ([AgentFileAttachment], AgentTabSession) -> UUID?,
        markAttachmentsConsumed: @escaping (AgentTabSession, UUID?) -> Void,
        stageConsumedAttachmentFilesForDeferredCleanup: @escaping ([AgentFileAttachment], AgentTabSession) -> Void,
        consumeDeferredAttachmentCleanup: @escaping (AgentTabSession, Bool) -> Void,
        finalizeAttachmentsForTurn: @escaping (AgentTabSession, UUID?, DomainAgentRunAttachmentTurnDisposition) -> Void
    ) {
        self.reserveAttachmentsForTurn = reserveAttachmentsForTurn
        self.markAttachmentsConsumed = markAttachmentsConsumed
        self.stageConsumedAttachmentFilesForDeferredCleanup = stageConsumedAttachmentFilesForDeferredCleanup
        self.consumeDeferredAttachmentCleanup = consumeDeferredAttachmentCleanup
        self.finalizeAttachmentsForTurn = finalizeAttachmentsForTurn
    }
}

/// Session binding/run-state observation invoked from the central run
/// execution routing points. Not UI-only: alongside presentation binding
/// updates, the app host also observes MCP-controlled session state from
/// this callback, so it is classified as host binding observation rather
/// than pure presentation.
///
/// Authority: host binding/state observation projection. Never
/// authoritative for run lifecycle decisions.
package struct AgentRunBindingObservationHooks {
    package let updateBindings: (AgentTabSession) -> Void
    package let providerResolvedDefaultModel: (_ session: AgentTabSession, _ sourceRowID: UUID, _ previousModel: String, _ ownership: AgentRunOwnership) -> Void

    package init(
        updateBindings: @escaping (AgentTabSession) -> Void,
        providerResolvedDefaultModel: @escaping (_ session: AgentTabSession, _ sourceRowID: UUID, _ previousModel: String, _ ownership: AgentRunOwnership) -> Void
    ) {
        self.updateBindings = updateBindings
        self.providerResolvedDefaultModel = providerResolvedDefaultModel
    }
}

/// Transcript projection of provider stream events and terminal finalization.
///
/// Authority: transcript projection.
package struct AgentRunTranscriptProjectionHooks {
    package let handleHeadlessStreamResult: (AIStreamResult, AgentTabSession, UUID, UUID) async -> Void
    package let finalizeStreamingItems: (AgentTabSession) -> Void
    package let finalizePendingToolCalls: (AgentTabSession, AgentSessionRunState) -> Void
    package let finalizePendingToolCallsWithUpperBound: (AgentTabSession, AgentSessionRunState, Int?) -> Void
    package let flushPendingAssistantDelta: (AgentTabSession) -> Void
    package let beginClaudeProviderOutputSegment: (AgentTabSession) -> Void
    package let clearPendingAssistantDelta: (AgentTabSession) -> Void

    package init(
        handleHeadlessStreamResult: @escaping (AIStreamResult, AgentTabSession, UUID, UUID) async -> Void,
        finalizeStreamingItems: @escaping (AgentTabSession) -> Void,
        finalizePendingToolCalls: @escaping (AgentTabSession, AgentSessionRunState) -> Void,
        finalizePendingToolCallsWithUpperBound: @escaping (AgentTabSession, AgentSessionRunState, Int?) -> Void,
        flushPendingAssistantDelta: @escaping (AgentTabSession) -> Void,
        beginClaudeProviderOutputSegment: @escaping (AgentTabSession) -> Void,
        clearPendingAssistantDelta: @escaping (AgentTabSession) -> Void
    ) {
        self.handleHeadlessStreamResult = handleHeadlessStreamResult
        self.finalizeStreamingItems = finalizeStreamingItems
        self.finalizePendingToolCalls = finalizePendingToolCalls
        self.finalizePendingToolCallsWithUpperBound = finalizePendingToolCallsWithUpperBound
        self.flushPendingAssistantDelta = flushPendingAssistantDelta
        self.beginClaudeProviderOutputSegment = beginClaudeProviderOutputSegment
        self.clearPendingAssistantDelta = clearPendingAssistantDelta
    }
}

/// One composed provider message plus what the caller owes and may do with it.
///
/// Named for the same reason its text-shaped sibling is: a tuple would let a call site keep
/// compiling while silently ignoring the abort.
package struct AgentSessionLinkDecoratedAgentMessage {
    package var quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime?
    package var dispatchContext: AgentSessionLinkDispatchContext?
    package let message: AgentMessage
    package let claim: AgentSessionLinkOutboundPromptClaim?
    /// The dispatch required a lane batch it could not be given. Make no physical provider call.
    package let mustAbortDispatch: Bool

    package init(
        quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime?,
        dispatchContext: AgentSessionLinkDispatchContext?,
        message: AgentMessage,
        claim: AgentSessionLinkOutboundPromptClaim?,
        mustAbortDispatch: Bool
    ) {
        self.quietMarkerProducerLifetime = quietMarkerProducerLifetime
        self.dispatchContext = dispatchContext
        self.message = message
        self.claim = claim
        self.mustAbortDispatch = mustAbortDispatch
    }
}

/// Cancellation of pending approvals/questions/reviews when a run settles.
///
/// Authority: approval/interaction brokerage.
package struct AgentRunInteractionHooks {
    package let cancelPendingQuestion: (AgentTabSession) -> Void
    package let cancelPendingApproval: (AgentTabSession) -> Void
    package let cancelPendingApplyEditsReview: (AgentTabSession, String) -> Void
    package let cancelPendingWorktreeMergeReview: (AgentTabSession, String) -> Void
    package let publishPendingApprovalChange: (AgentTabSession) -> Void
    package var drainPendingEffects: (AgentTabSession) async -> Void

    package init(
        cancelPendingQuestion: @escaping (AgentTabSession) -> Void,
        cancelPendingApproval: @escaping (AgentTabSession) -> Void,
        cancelPendingApplyEditsReview: @escaping (AgentTabSession, String) -> Void,
        cancelPendingWorktreeMergeReview: @escaping (AgentTabSession, String) -> Void,
        publishPendingApprovalChange: @escaping (AgentTabSession) -> Void = { _ in },
        drainPendingEffects: @escaping (AgentTabSession) async -> Void = { _ in }
    ) {
        self.cancelPendingQuestion = cancelPendingQuestion
        self.cancelPendingApproval = cancelPendingApproval
        self.cancelPendingApplyEditsReview = cancelPendingApplyEditsReview
        self.cancelPendingWorktreeMergeReview = cancelPendingWorktreeMergeReview
        self.publishPendingApprovalChange = publishPendingApprovalChange
        self.drainPendingEffects = drainPendingEffects
    }
}

/// Adapter into the canonical durable terminal settlement authority
/// (`DomainAgentRunSessionStore` behind the host's publication surface).
///
/// Authority: canonical lifecycle command/event adaptation. The terminal
/// commit barrier drives these exactly once per settled run attempt.
package struct AgentRunTerminalSettlementHooks {
    package let prepareTerminalPublication: (AgentTabSession) -> Void
    package let makeTerminalPublicationEnvelope: (
        AgentTabSession,
        AgentRunOwnership,
        AgentSessionRunState,
        UUID?,
        DomainAgentRunSnapshot.FailureReason?
    ) -> AgentRunTerminalPublicationEnvelope?
    package let publishTerminalCommit: (
        AgentTabSession,
        AgentRunTerminalCommitRevision,
        AgentRunEpochTransitionKind?
    ) async -> AgentRunTerminalPublicationResult
    package var onSelfCompactTerminalSettled: @MainActor (
        AgentTabSession,
        AgentRunTerminalCommitRevision,
        AgentRunTerminalPublicationResult,
        @escaping AgentDispatchCondition
    ) -> Void

    package init(
        prepareTerminalPublication: @escaping (AgentTabSession) -> Void,
        makeTerminalPublicationEnvelope: @escaping (
            AgentTabSession,
            AgentRunOwnership,
            AgentSessionRunState,
            UUID?,
            DomainAgentRunSnapshot.FailureReason?
        ) -> AgentRunTerminalPublicationEnvelope?,
        publishTerminalCommit: @escaping (
            AgentTabSession,
            AgentRunTerminalCommitRevision,
            AgentRunEpochTransitionKind?
        ) async -> AgentRunTerminalPublicationResult,
        onSelfCompactTerminalSettled: @escaping @MainActor (
            AgentTabSession,
            AgentRunTerminalCommitRevision,
            AgentRunTerminalPublicationResult,
            @escaping AgentDispatchCondition
        ) -> Void = { _, _, _, _ in }
    ) {
        self.prepareTerminalPublication = prepareTerminalPublication
        self.makeTerminalPublicationEnvelope = makeTerminalPublicationEnvelope
        self.publishTerminalCommit = publishTerminalCommit
        self.onSelfCompactTerminalSettled = onSelfCompactTerminalSettled
    }
}

/// Continuation of a settled or steered run (follow-up starts, MCP wakes).
///
/// Authority: lifecycle command issuance back into the host.
package struct AgentRunContinuationHooks {
    package let startFollowUpRun: (AgentTabSession, AgentTabSession.PendingInstruction) -> Void
    package let startTypedACPFollowUpRun: (AgentTabSession, AgentTabSession.PendingInstruction) -> Void
    /// Wakes MCP waiters once a steering instruction has actually been delivered to the provider.
    package let signalMCPInstructionDelivered: (_ session: AgentTabSession) async -> Void

    package init(
        startFollowUpRun: @escaping (AgentTabSession, AgentTabSession.PendingInstruction) -> Void,
        startTypedACPFollowUpRun: @escaping (AgentTabSession, AgentTabSession.PendingInstruction) -> Void,
        signalMCPInstructionDelivered: @escaping (_ session: AgentTabSession) async -> Void
    ) {
        self.startFollowUpRun = startFollowUpRun
        self.startTypedACPFollowUpRun = startTypedACPFollowUpRun
        self.signalMCPInstructionDelivered = signalMCPInstructionDelivered
    }
}

/// Pure runtime-owned terminal & turn-input hooks subset shared across runners and hosts.
package struct AgentRunCoreHooks {
    package let usage: AgentRunUsageAccountingHooks
    package let attachments: AgentRunAttachmentLifecycleHooks
    package let presentation: AgentRunPresentationHooks
    package let bindingObservation: AgentRunBindingObservationHooks
    package let queuedWorkRecovery: AgentQueuedWorkRecoveryHooks
    package let persistence: AgentRunPersistenceHooks
    package let transcript: AgentRunTranscriptProjectionHooks
    package let interactions: AgentRunInteractionHooks
    package let terminalSettlement: AgentRunTerminalSettlementHooks
    package let continuation: AgentRunContinuationHooks

    package init(
        usage: AgentRunUsageAccountingHooks,
        attachments: AgentRunAttachmentLifecycleHooks,
        presentation: AgentRunPresentationHooks,
        bindingObservation: AgentRunBindingObservationHooks,
        queuedWorkRecovery: AgentQueuedWorkRecoveryHooks,
        persistence: AgentRunPersistenceHooks,
        transcript: AgentRunTranscriptProjectionHooks,
        interactions: AgentRunInteractionHooks,
        terminalSettlement: AgentRunTerminalSettlementHooks,
        continuation: AgentRunContinuationHooks
    ) {
        self.usage = usage
        self.attachments = attachments
        self.presentation = presentation
        self.bindingObservation = bindingObservation
        self.queuedWorkRecovery = queuedWorkRecovery
        self.persistence = persistence
        self.transcript = transcript
        self.interactions = interactions
        self.terminalSettlement = terminalSettlement
        self.continuation = continuation
    }

    @MainActor
    package func prepareNonCodexTurnInputs(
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
    package func commitAcquireFailure(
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
    /// The returned binding retains that object directly and never re-resolves it through the tab dictionary.
    @MainActor
    package func bindTerminalSession(
        _ session: AgentTabSession
    ) -> any AgentRunTerminalSessionBinding {
        AgentRunBoundTerminalSession(session: session, hooks: self)
    }
}

#if DEBUG
    @MainActor
    private final class DebugQuietTerminalObservationDelegate: AgentRunTerminalObservationDelegate {
        // Keep the completion check paired with the flush even if a new attempt replaces the hooks.
        private let flush: (@MainActor () async -> Bool)?
        private let isComplete: AgentDispatchCondition

        init(session: AgentTabSession) {
            flush = session.test_flushQuietToolObservations
            isComplete = session.test_quietToolObservationsAreComplete
        }

        var canFlushQuietToolObservations: Bool {
            flush != nil
        }

        func flushQuietToolObservations() async -> Bool {
            guard let flush else { return false }
            return await flush()
        }

        func quietToolObservationsAreComplete() -> Bool {
            isComplete()
        }
    }
#endif

@MainActor
private final class AgentRunBoundTerminalSession: AgentRunTerminalSessionBinding {
    private let session: AgentTabSession
    private let hooks: AgentRunCoreHooks
    private let successorFence: AgentRunStartStopFence
    var terminalObservations: (any AgentRunTerminalObservationDelegate)?

    init(session: AgentTabSession, hooks: AgentRunCoreHooks) {
        self.session = session
        self.hooks = hooks
        successorFence = AgentRunStartStopFence(session: session)
        #if DEBUG
            terminalObservations = DebugQuietTerminalObservationDelegate(session: session)
        #endif
    }

    var tabID: UUID {
        session.tabID
    }

    var lifecycle: AgentRunAttemptLifecycle {
        session.runLifecycle
    }

    func validatesOwnership(_ ownership: AgentRunOwnership, expectedRunID: UUID?) -> Bool {
        session.isCurrentRunAttemptForCurrentBinding(ownership, expectedRunID: expectedRunID)
    }

    var providerDrainGeneration: UInt64 {
        session.providerTerminalDrainGeneration
    }

    var terminalTurnID: UUID? {
        session.items.last(where: { $0.kind == .user })?.id
    }

    var queuedFollowUp: AgentRunPendingInstruction? {
        guard let first = session.pendingInstructions.first else { return nil }
        // The native fallback queue owns ordinary retries for this provider.
        guard session.selectedAgent != .codexExec || first.queuedTurn != nil else { return nil }
        return first
    }

    func setFollowUpPending(_ pending: Bool) {
        session.mcpFollowUpRunPending = pending
    }

    func removeFirstQueuedFollowUp() -> AgentRunPendingInstruction? {
        guard !session.pendingInstructions.isEmpty else { return nil }
        return session.pendingInstructions.removeFirst()
    }

    var preservesStaleQueuedInput: Bool {
        session.pendingInstructions.first?.canDeliverThroughInstructionWait == false
    }

    func appendError(_ text: String) {
        session.appendItem(AgentChatItem.error(text, sequenceIndex: session.nextSequenceIndex))
    }

    func finishActiveState(ownership: AgentRunOwnership, terminalState: AgentSessionRunState, source: String) {
        session.agentTask = nil
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.waitingPrompt = nil
        session.runState = terminalState
        _ = session.endRunAttempt(ifCurrent: ownership, source: source)
    }

    func retainProcessRunIdentity(_ runID: UUID, terminalTurnID: UUID) {
        AgentModeProcessRunIdentity.retainProcessRunID(runID, inTranscriptTurnID: terminalTurnID, for: session)
    }

    var sourceItemsRevision: Int {
        session.sourceItemsRevision
    }

    var assistantDeltaFlushGeneration: UInt64 {
        session.assistantDeltaFlushGeneration
    }

    var latestFailureText: String? {
        AgentTranscriptIO.latestErrorText(from: session.transcript, latestTurnOnly: true)
            ?? AgentTranscriptIO.latestErrorText(from: session.transcript, latestTurnOnly: false)
    }

    func sealQuietCheckIn(
        owner: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        normal: Bool,
        hasSuccessor: Bool
    ) {
        session.sealQuietCheckIn(owner: owner, terminalState: terminalState, normal: normal, hasSuccessor: hasSuccessor)
    }

    func flushPendingAssistantDelta() {
        hooks.transcript.flushPendingAssistantDelta(session)
    }

    func finalizeStreamingItems() {
        hooks.transcript.finalizeStreamingItems(session)
    }

    func finalizePendingToolCalls(_ terminalState: AgentSessionRunState) {
        hooks.transcript.finalizePendingToolCalls(session, terminalState)
    }

    func finalizeNonCodexTurnUsage() {
        hooks.usage.finalizeNonCodexTurnUsage(session, nil, nil, nil)
    }

    func cancelPendingInteractions(reviewReason: String) {
        if session.hasOwnPendingQuietInteraction { session.noteAcceptedTaskInput() }
        hooks.interactions.cancelPendingQuestion(session)
        hooks.interactions.cancelPendingApproval(session)
        hooks.interactions.cancelPendingApplyEditsReview(session, reviewReason)
        hooks.interactions.cancelPendingWorktreeMergeReview(session, reviewReason)
    }

    func finalizeAttachments(reservationID: UUID?, disposition: DomainAgentRunAttachmentTurnDisposition) {
        hooks.attachments.finalizeAttachmentsForTurn(session, reservationID, disposition)
    }

    func setAgentRunInactive() {
        hooks.presentation.setAgentRunActive(session, false)
    }

    func prepareTerminalPublication() {
        hooks.terminalSettlement.prepareTerminalPublication(session)
    }

    func makeTerminalPublicationEnvelope(
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        expectedRunID: UUID?,
        failureReason: DomainAgentRunSnapshot.FailureReason?
    ) -> AgentRunTerminalPublicationEnvelope? {
        hooks.terminalSettlement.makeTerminalPublicationEnvelope(
            session,
            ownership,
            terminalState,
            expectedRunID,
            failureReason
        )
    }

    func updateBindings() {
        hooks.bindingObservation.updateBindings(session)
    }

    func notifyAgentTurnComplete() {
        hooks.presentation.notifyAgentTurnComplete(session)
    }

    func notifyAgentTurnFailed(_ errorText: String?) {
        hooks.presentation.notifyAgentTurnFailed(session, errorText)
    }

    func scheduleSave() {
        hooks.persistence.scheduleSave(session)
    }

    func publishTerminalCommit(
        revision: AgentRunTerminalCommitRevision,
        successorKind: AgentRunEpochTransitionKind?
    ) async -> AgentRunTerminalPublicationResult {
        await hooks.interactions.drainPendingEffects(session)
        return await hooks.terminalSettlement.publishTerminalCommit(session, revision, successorKind)
    }

    func permitsTerminalSuccessor(
        revision: AgentRunTerminalCommitRevision,
        publicationResult: AgentRunTerminalPublicationResult
    ) -> Bool {
        hooks.queuedWorkRecovery.isCurrentSessionBinding(session, successorFence)
            && successorFence.permitsTerminalSuccessor(of: session, revision: revision, publication: publicationResult)
    }

    func startFollowUpRun(_ instruction: AgentRunPendingInstruction) {
        hooks.continuation.startFollowUpRun(session, instruction)
    }

    func onSelfCompactTerminalSettled(
        revision: AgentRunTerminalCommitRevision,
        publicationResult: AgentRunTerminalPublicationResult,
        teardownSettled: @escaping AgentDispatchCondition
    ) {
        hooks.terminalSettlement.onSelfCompactTerminalSettled(session, revision, publicationResult, teardownSettled)
    }
}

@MainActor
package extension OracleBackgroundAwareness {
    func reserve(session: AgentTabSession, providerID: ObjectIdentifier?, registry: OracleBackgroundInvocationRegistry? = nil) -> Reservation? {
        guard let owner = session.oracleBackgroundOwner, let runID = session.runID,
              owner.binding == session.persistentSessionBindingIdentity,
              !session.bindingTransitionInProgress else { return nil }
        let registry = registry ?? OracleBackgroundInvocationRegistry.shared
        return reserve(owner: owner, runID: runID, providerID: providerID, registry: registry)
    }
}
