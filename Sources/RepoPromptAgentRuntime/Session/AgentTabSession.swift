import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore

// MARK: - Agent Tab Session

/// Authoritative per-tab Agent Mode state for session binding, creation, runs, and the transcript.
/// Presentation observes this state through the existing session observation callbacks.
@MainActor
package final class AgentTabSession {
    package typealias SessionAction = @MainActor () -> Void

    package let tabID: UUID
    package let perfRecorder: any AgentModePerfRecording
    package var suppressSourceItemsChanged = false

    /// Cached result of `AgentTranscriptIO.lastUserInteractionDate(in: items)`.
    /// Invalidated on every `items` mutation so sidebar sorting stays O(1) for unchanged sessions.
    private var cachedLastUserInteractionDate: Date??

    /// Canonical runtime source-item suffix. Coordinators and tests mutate this list,
    /// but it only retains the mutable full-detail working turns; older compacted
    /// history lives in `transcript` and should not be rehydrated back into this array.
    package var items: [AgentChatItem] = [] {
        didSet {
            cachedLastUserInteractionDate = nil
            guard !suppressSourceItemsChanged else { return }
            repairStoredSourceItemsIfNeeded(diagnosticContext: "items.didSet")
            rebuildSourceItemDerivedState()
            invalidateLocalInputStructure()
            onSourceItemsChanged?(self, .structural)
            notifySourceItemsCommitted()
        }
    }

    package var lastUserInteractionDate: Date? {
        if let cached = cachedLastUserInteractionDate {
            return cached
        }
        #if DEBUG
            test_lastUserInteractionDateScanCount &+= 1
        #endif
        let computed = AgentTranscriptIO.lastUserInteractionDate(in: items)
        cachedLastUserInteractionDate = .some(computed)
        return computed
    }

    package var localInputIndex = AgentSessionLinkRetainedLocalInputIndex()
    package var localInputCanonicalCommitPending = false
    package var localComposerCandidates: [UUID: LocalComposerCandidate] = [:]

    package typealias LocalComposerCandidate = AgentLocalComposerCandidate

    /// Identity-only ingress token. No raw draft or provider-formatted text is retained here.
    package func registerLocalComposerCandidate(itemID: UUID, at position: Int) -> UUID {
        let token = UUID()
        assert(items.indices.contains(position) && items[position].id == itemID)
        localComposerCandidates[token] = LocalComposerCandidate(itemID: itemID, fence: AgentRunStartStopFence(session: self), position: position)
        return token
    }

    package func hasLocalComposerCandidate(itemID: UUID, fence: AgentRunStartStopFence) -> Bool {
        localComposerCandidates.values.contains { $0.itemID == itemID && $0.fence == fence }
    }

    package typealias LocalComposerDisposition = AgentLocalComposerDisposition

    @discardableResult
    package func settleLocalComposerOrigin(_ token: UUID?, disposition: LocalComposerDisposition) -> Bool {
        guard let token, let candidate = localComposerCandidates.removeValue(forKey: token),
              disposition == .retained,
              candidate.fence.binding == persistentSessionBindingIdentity else { return false }
        if let position = candidate.position {
            guard items.indices.contains(position), items[position].id == candidate.itemID,
                  items[position].kind == .user, !items[position].hasNonLocalProvenance,
                  !items[position].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            // Provenance changes neither activity timestamps nor lifecycle observations.
            suppressSourceItemsChanged = true
            items[position].userInputOrigin = .localComposer
            suppressSourceItemsChanged = false
            localInputIndex.settle(items[position], at: position)
            finishIncrementalSourceItemsMutation(.replace(index: position, previousKind: .user, currentKind: .user))
        } else {
            // Only a still-owned producer token may settle an exact canonical request that left
            // the mutable suffix during retention. Typed history copies without a token cannot
            // allocate an event. Genuine history replacement/binding changes retire these tokens.
            guard !localInputCanonicalCommitPending,
                  let turnIndex = transcript.turns.firstIndex(where: { $0.request?.id == candidate.itemID }),
                  var request = transcript.turns[turnIndex].request,
                  !request.hasNonLocalProvenance,
                  !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            request.userInputOrigin = .localComposer
            transcript.turns[turnIndex].request = request
            localInputIndex.settle(request.toItem(), at: nil)
            // Entry ruled out other pending work; the index has synchronously projected the
            // exact provenance mutation that transcript.didSet just marked pending.
            localInputCanonicalCommitPending = false
            finishIncrementalSourceItemsMutation(.structural)
        }
        isDirty = true
        return true
    }

    /// Preserve only exact identities through retention's working-list replacement. Content and
    /// true canonical absence are reconciled by the existing canonical seed, not this suffix.
    package func reconcileLocalInputWorkingPositions(_ newItems: [AgentChatItem]) {
        let tracked = Set(localInputIndex.records.map(\.itemID)).union(localComposerCandidates.values.map(\.itemID))
        var positions: [UUID: Int] = [:]
        for (position, item) in newItems.enumerated() where tracked.contains(item.id) {
            positions[item.id] = position
        }
        localInputIndex.reconcileWorkingPositions(positions)
        for token in Array(localComposerCandidates.keys) {
            guard var candidate = localComposerCandidates[token] else { continue }
            candidate.position = positions[candidate.itemID]
            localComposerCandidates[token] = candidate
        }
    }

    /// A committed batch is not a structural rebuild: tracked items the batch removed are
    /// per-record deletions by identity, still-present tracked items reconcile content and
    /// position, and a candidate whose row the batch removed is retired so a later settle
    /// cannot resurrect it through the canonical-only path.
    package func reconcileLocalInputBatchDiff(from previousItems: [AgentChatItem], to newItems: [AgentChatItem]) {
        let trackedIDs = Set(localInputIndex.records.map(\.itemID)).union(localComposerCandidates.values.map(\.itemID))
        guard !trackedIDs.isEmpty else { return }
        var newItemsByID: [UUID: AgentChatItem] = [:]
        for item in newItems where trackedIDs.contains(item.id) {
            newItemsByID[item.id] = item
        }
        var removedTrackedIDs: Set<UUID> = []
        var previousItemsByID: [UUID: AgentChatItem] = [:]
        for item in previousItems where trackedIDs.contains(item.id) {
            previousItemsByID[item.id] = item
            if newItemsByID[item.id] == nil { removedTrackedIDs.insert(item.id) }
        }
        if !removedTrackedIDs.isEmpty {
            localInputIndex.markDeleted(removedTrackedIDs)
            // A removed row also retires an unsettled candidate for it: the producer's row is
            // gone, so a late settle must not allocate an ordinal through the canonical path.
            localComposerCandidates = localComposerCandidates.filter { !removedTrackedIDs.contains($0.value.itemID) }
        }
        reconcileLocalInputWorkingPositions(newItems)
        for record in localInputIndex.records where !record.isDeleted {
            guard let position = record.sourcePosition, let item = newItemsByID[record.itemID] else { continue }
            // Unchanged rows skip re-projection: relies on `AgentChatItem.==` covering every
            // field `Content.project` reads (kind, userInputOrigin, nonlocal provenance, text).
            if previousItemsByID[record.itemID] == item { continue }
            localInputIndex.replace(item, at: position)
        }
    }

    package func installLocalInputSeed(_ seed: AgentSessionLinkRetainedLocalInputIndex.Seed) {
        localInputIndex.install(seed)
        localInputCanonicalCommitPending = false
    }

    #if DEBUG
        package var test_unsettledLocalComposerCandidateCount: Int {
            localComposerCandidates.count
        }
    #endif

    package func invalidateLocalInputStructure() {
        localComposerCandidates.removeAll()
        localInputIndex.invalidateStructure()
    }

    package var transcript: AgentTranscript = .empty {
        didSet {
            localInputCanonicalCommitPending = true
            remoteTranscriptMutationRevision &+= 1
            cachedCanonicalLinkTranscript = nil
        }
    }

    package private(set) var remoteTranscriptMutationRevision: UInt64 = 0
    /// Revision-keyed canonical transcript cache for overseen `agent_run` / `agent_manage`
    /// reads. Invalidated on every transcript write, even if the source items have not changed.
    package var cachedCanonicalLinkTranscript: (transcriptRevision: UInt64, canonical: AgentSessionLinkCanonicalTranscript)?
    /// Owned presentation, viewport, transcript-projection cache, and streaming-display buffer state.
    package var uiState = AgentTabSessionUIState()
    private var draftIntake: (binding: AgentPersistentSessionBindingIdentity?, generation: UInt64, count: Int)?

    package var hasDraftIntake: Bool {
        guard let draftIntake else { return false }
        return draftIntake.binding == persistentSessionBindingIdentity && draftIntake.generation == bindingTransitionGeneration
    }

    /// A drop can be abandoned without invoking its completion. The captured
    /// lifetime also covers the gap between paste and publication of the imported file.
    package func beginDraftAttachmentIntake() -> AgentRuntimeSubscription {
        let binding = persistentSessionBindingIdentity
        let generation = bindingTransitionGeneration
        let wasOccupied = hasLinkedWakeDraft
        let pending = hasDraftIntake ? draftIntake?.count ?? 0 : 0
        draftIntake = (binding, generation, pending + 1)
        if !wasOccupied { noteDraftOccupancyChanged() }
        return AgentRuntimeSubscription { [weak self] in
            Task { @MainActor in
                guard let self, let intake = self.draftIntake, intake.binding == binding, intake.generation == generation,
                      self.hasDraftIntake else { return }
                self.draftIntake = intake.count > 1 ? (binding, generation, intake.count - 1) : nil
                if !self.hasLinkedWakeDraft { self.noteDraftOccupancyChanged() }
            }
        }
    }

    package var hasLinkedWakeDraft: Bool {
        composerState.hasDraft || hasDraftIntake
    }

    private func noteDraftOccupancyChanged() {
        if oversight.pendingAutoWake != nil || oversight.autoWakeReevaluationOwed {
            onLinkedWakeComposerChange?(self)
        }
    }

    package var onLinkedWakeComposerChange: ((AgentTabSession) -> Void)?

    /// Owned composer draft, workflow, and pending-attachment state (not broadcast on keystrokes;
    /// attachment setters notify state observers explicitly).
    package var composerState = AgentTabSessionComposerState() {
        didSet {
            if let switchInputChanges,
               oldValue.draftMutationGeneration != composerState.draftMutationGeneration
               || oldValue.selectedWorkflow?.id != composerState.selectedWorkflow?.id
               || oldValue.pendingFileAttachments != composerState.pendingFileAttachments
               || oldValue.pendingTaggedFileAttachments != composerState.pendingTaggedFileAttachments
            {
                switchInputChanges.send(())
            }
            if oldValue.hasDraft != composerState.hasDraft, !hasDraftIntake {
                noteDraftOccupancyChanged()
            }
        }
    }

    /// Owned ephemeral raw tool-result payloads and per-item render revisions.
    package var ephemeralToolResultPayloads = AgentEphemeralToolResultPayloadStore()
    /// Owned context-window capacity and live usage vouching state machine.
    package var contextUsageState = AgentSessionContextUsageState()
    /// Owned durable origin workflow and latest run-start metadata.
    package var runMetadata = AgentSessionRunMetadata()
    /// Owned volatile ACP model-parameter revision tracker.
    package var acpModelParameterTracker = AgentACPModelParameterSelectionTracker() {
        didSet {
            if let switchInputChanges, oldValue.selections != acpModelParameterTracker.selections {
                switchInputChanges.send(())
            }
        }
    }

    package var ephemeralToolResultPayloadByItemID: [UUID: String] {
        get { ephemeralToolResultPayloads.payloadByItemID }
        set { ephemeralToolResultPayloads.payloadByItemID = newValue }
    }

    package var ephemeralToolResultPayloadRevisionByItemID: [UUID: Int] {
        get { ephemeralToolResultPayloads.revisionByItemID }
        set { ephemeralToolResultPayloads.revisionByItemID = newValue }
    }

    package var liveItemIDs: Set<UUID> = []
    package var toolCorrelationIndexes = ToolCorrelationIndexes()
    package var onSourceItemsChanged: ((AgentTabSession, AgentSourceItemsMutation) -> Void)?
    weak var writerStore: AgentSessionRuntimeStore?

    func invalidateWriterState() {
        if let activeAgentSessionID {
            writerStore?.invalidateWriterRunState(sessionID: activeAgentSessionID)
        }
    }

    func withdrawStartupCatalog() {
        if let activeAgentSessionID {
            writerStore?.withdrawStartupCatalog(sessionID: activeAgentSessionID)
        }
    }

    package var onRunStateChanged: ((AgentTabSession) -> Void)?
    package var onTerminalCommitSettled: ((AgentTabSession) -> Void)?
    /// Activation went set → cleared/replaced. Fired synchronously from `oversight.didSet`; never
    /// for nil → nil or nil → set.
    package var onOverseerActivationRetired: ((AgentTabSession, AgentSessionOverseerActivation) -> Void)?
    /// `bindingTransitionInProgress` went true → false (success, failure, or abandoned-then-finished).
    /// Presentation only.
    package var onBindingTransitionSettled: ((AgentTabSession) -> Void)?
    #if DEBUG
        package private(set) var test_lastUserInteractionDateScanCount = 0
        package var test_incrementalRetentionCompactionCount = 0
        package var test_fullRetentionPayloadMapScannedItemCount = 0
    #endif

    /// Run state
    package var runState: AgentSessionRunState = .idle {
        didSet {
            guard runState != oldValue else { return }
            invalidateWriterState()
            onRunStateChanged?(self)
            notifyInteractionStateChanged()
            if oldValue.isActive != runState.isActive {
                notifyBannerStateChanged()
            }
        }
    }

    package var runningStatusText: String? {
        didSet {
            guard runningStatusText != oldValue else { return }
            sessionChanges.send([.presentation, .mcp])
        }
    }

    /// Empty input destination; workflows are deliberately checked by the caller.
    package var isEmptyFirstSendDestination: Bool {
        !runState.isActive
            && !hasSentFirstMessage
            && runID == nil
            && activeRunAttemptID == nil
            && items.isEmpty
            && transcript.turns.isEmpty
            && pendingFileAttachments.isEmpty
            && pendingTaggedFileAttachments.isEmpty
    }

    /// Unstarted execution state, independent of host, handoff and preparation eligibility.
    package var hasEmptyIdleExecutionLocation: Bool {
        !hasSentFirstMessage
            && runState == .idle
            && runID == nil
            && activeRunAttemptID == nil
            && providerSessionID == nil
            && codexConversationID == nil
            && worktreeBindings.isEmpty
            && items.isEmpty
            && transcript.turns.isEmpty
    }

    package func updateRunningStatus(_ text: String?, source: RunningStatusSource?) -> Bool {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (normalized?.isEmpty == false) ? normalized : nil
        let normalizedSource = value == nil ? nil : source
        guard runningStatusText != value || runningStatusSource != normalizedSource else { return false }
        runningStatusText = value
        runningStatusSource = normalizedSource
        return true
    }

    var directSends = AgentDirectSendQueue()

    /// Ephemeral cancellation generation and managed-stop gate; never persisted.
    package var stopState = AgentRunStopState() {
        didSet {
            if oldValue.explicitStopGeneration != stopState.explicitStopGeneration {
                withdrawDirectSends()
            }
            if oldValue.cancellationGeneration != stopState.cancellationGeneration
                || oldValue.activeManagedStopID != stopState.activeManagedStopID
            {
                withdrawStartupCatalog()
                noteMonitorObservationInputsChanged()
            }
        }
    }

    package var claudeTerminalAnchor: (AgentRunOwnership, AgentRunTerminalCommitBarrier.TerminalAnchor)?
    /// Sequence index recorded when the active run attempt began, used so a trailing `final_content`
    /// cannot overwrite an assistant bubble from an earlier turn.
    package var activeRunAttemptStartSequenceIndex: (attemptID: UUID, startSequenceIndex: Int)?
    /// A provider execution that starts after host input owns a fresh assistant segment,
    /// even when its deferred predecessor keeps the same run attempt alive.
    package var claudeProviderOutputBoundary: (attemptID: UUID, startSequenceIndex: Int)?
    /// Provider starts already consumed by the current attempt that still need a terminal owner.
    package var claudeLiveSuccessorTurnIDs: Set<UUID> = []
    /// Host inputs accepted by Claude for this attempt, regardless of later steer protection.
    package var claudeAcceptedHostTurnIDs: Set<UUID> = []

    /// Non-cooperative host inputs accepted by Claude for this attempt.
    /// Only legacy superseding inputs reset accumulated predecessor outcomes and live provider successors.
    package var claudeLegacyHostTurnIDs: Set<UUID> = []
    package func acceptClaudeHostTurn(_ turnID: UUID, isCooperative: Bool = false) {
        claudeExpectedTurnIDs.insert(turnID)
        claudeAcceptedHostTurnIDs.insert(turnID)
        guard !isCooperative else { return }
        claudeLegacyHostTurnIDs.insert(turnID)
        let supersededProviderIDs = claudeLiveSuccessorTurnIDs
        for index in pendingClaudeSteeringInstructions.indices
            where pendingClaudeSteeringInstructions[index].targetRunAttemptID == activeRunAttemptID
        {
            pendingClaudeSteeringInstructions[index].supersedingProtectedTurnIDs.subtract(supersededProviderIDs)
        }
        claudeLiveSuccessorTurnIDs.removeAll()
    }

    package func terminalAnchor(for ownership: AgentRunOwnership) -> AgentRunTerminalCommitBarrier.TerminalAnchor {
        claudeTerminalAnchor.flatMap { $0.0 == ownership ? $0.1 : nil } ?? .automatic
    }

    package var activeAgentRunStartedAt: Date?
    /// Durable identity of the workflow applied to the first accepted run.
    package var originWorkflowID: String? {
        get { runMetadata.originWorkflowID }
        set { runMetadata.originWorkflowID = newValue }
    }

    package var originWorkflowDisplayName: String? {
        get { runMetadata.originWorkflowDisplayName }
        set { runMetadata.originWorkflowDisplayName = newValue }
    }

    /// Durable start time of the most recently accepted run. Do not derive
    /// this from `activeAgentRunStartedAt`, which is cleared at run end.
    package var lastRunStartedAt: Date? {
        get { runMetadata.lastRunStartedAt }
        set { runMetadata.lastRunStartedAt = newValue }
    }

    @discardableResult
    package func recordRunMetadataIfAccepted(
        wasActiveBeforeStart: Bool,
        dispatchAccepted: Bool,
        workflow: AgentWorkflowDefinition?,
        startedAt: Date
    ) -> Bool {
        runMetadata.recordIfAccepted(
            wasActiveBeforeStart: wasActiveBeforeStart,
            dispatchAccepted: dispatchAccepted,
            workflow: workflow,
            startedAt: startedAt
        )
    }

    @discardableResult
    package func recordAcceptedRunMetadata(
        workflow: AgentWorkflowDefinition?,
        startedAt: Date = Date()
    ) -> Bool {
        runMetadata.recordAccepted(workflow: workflow, startedAt: startedAt)
    }

    package typealias DeferredActiveAgentRunTimerRollback = AgentDeferredActiveAgentRunTimerRollback

    package var deferredActiveAgentRunTimerRollback: DeferredActiveAgentRunTimerRollback?

    package typealias RunningStatusSource = AgentRunningStatusSource

    package typealias CodexReasoningSegmentState = AgentCodexReasoningSegmentState

    package typealias AgentTurnRuntimeAnchor = RepoPromptAgentRuntime.AgentTurnRuntimeAnchor

    package var pendingTurnRuntimeAnchors: [AgentTurnRuntimeAnchor] = []

    /// Tracks whether this session already contains a real user turn.
    /// Provider selection may still remain temporarily editable for a handoff destination
    /// until its first destination-side send succeeds.
    package var hasSentFirstMessage: Bool = false

    package var deservesProviderVisibleBranchSwitchNote: Bool {
        runState.isActive || providerSessionID != nil || !items.isEmpty || hasSentFirstMessage
    }

    /// Exact pending-start capability; runtime-only and never persisted.
    package var composerStartCancellation: AgentComposerStartCancellation? {
        didSet {
            if activeComposerSubmitAttempt == nil, oldValue != nil, composerStartCancellation == nil {
                noteDraftOccupancyChanged()
            }
            if (oldValue == nil) != (composerStartCancellation == nil) {
                notifyBannerStateChanged()
            }
        }
    }

    package var activeComposerSubmitAttempt: AgentComposerSubmitAttempt? {
        didSet {
            // Only the in-flight transition matters to an observer; attempt-internal churn does
            // not change what an overseeing caller can see.
            if (oldValue == nil) != (activeComposerSubmitAttempt == nil) {
                if activeComposerSubmitAttempt != nil || composerStartCancellation == nil { noteDraftOccupancyChanged() }
                noteMonitorObservationInputsChanged()
            } else if pendingHandoff.providerSwitchDelivery == .sending, oldValue?.id != activeComposerSubmitAttempt?.id {
                emitMonitorObservationSignal()
            }
        }
    }

    package var isComposerSubmissionInFlight: Bool {
        activeComposerSubmitAttempt != nil || composerStartCancellation != nil
    }

    /// These gate delivery readiness and published `idle_for_send`, so wake observers when either
    /// non-published transition changes.
    private var initialWorktreePreparationInProgress = false
    package var isPreparingInitialWorktree: Bool {
        get { initialWorktreePreparationInProgress || pendingHandoff.executionLocationFailure != nil }
        set {
            let wasPreparing = isPreparingInitialWorktree
            initialWorktreePreparationInProgress = newValue
            if wasPreparing != isPreparingInitialWorktree {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// A direct setter takes over the gate; an old runtime lease may only clear its own token.
    package var executionLocationChangeOwner: UUID?
    package var isChangingExecutionLocation: Bool = false {
        didSet {
            executionLocationChangeOwner = nil
            if oldValue != isChangingExecutionLocation {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Set while Handoff installs inherited worktree bindings on a never-activated destination.
    /// Debounced autosaves stay disarmed so the first durable record cannot be the provisional,
    /// unbound state; Handoff performs the destination's first save explicitly afterwards.
    package var isInstallingHandoffWorktreeBindings = false

    package var worktreeBindingTransitionOwner: UUID?
    package var worktreeBindingTransitionInProgress: Bool = false {
        didSet { worktreeBindingTransitionOwner = nil }
    }

    /// Runtime-only: an execution-worktree change this session requested for itself from its own
    /// live turn, applied at that turn's completed terminal boundary and then continued
    /// automatically. Owned by `AgentSessionWorktreeRuntime`.
    package var pendingSelfWorktreeRelocation: AgentSelfWorktreeRelocation? {
        didSet {
            if oldValue != pendingSelfWorktreeRelocation {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Wait/question state
    package var waitingPrompt: String? {
        didSet { notifyInteractionStateChanged() }
    }

    package var pendingAskUser: AgentAskUserPendingState? {
        didSet { notifyInteractionStateChanged() }
    }

    package var pendingUserInputRequest: AgentRequestUserInputRequest? {
        didSet { notifyInteractionStateChanged() }
    }

    package private(set) var pendingApprovals: [AgentApprovalRequest] = []

    package private(set) var pendingApproval: AgentApprovalRequest? {
        didSet { notifyInteractionStateChanged() }
    }

    package func enqueuePendingApproval(_ request: AgentApprovalRequest) {
        var didReplace = false
        var deduplicated: [AgentApprovalRequest] = []
        deduplicated.reserveCapacity(pendingApprovals.count + 1)
        for queued in pendingApprovals {
            guard queued.id == request.id || Self.pendingApprovalQueueRequestMatch(queued.requestID, request.requestID) else {
                deduplicated.append(queued)
                continue
            }
            guard !didReplace else { continue }
            deduplicated.append(request)
            didReplace = true
        }
        if !didReplace {
            deduplicated.append(request)
        }
        pendingApprovals = deduplicated
        syncPendingApproval()
    }

    private static func pendingApprovalQueueRequestMatch(
        _ lhs: AgentApprovalRequestID,
        _ rhs: AgentApprovalRequestID
    ) -> Bool {
        switch (lhs, rhs) {
        case let (.codex(left), .codex(right)):
            left.requestID == right.requestID
        default:
            lhs == rhs
        }
    }

    package func pendingApproval(matching id: UUID) -> AgentApprovalRequest? {
        pendingApprovals.first { $0.id == id }
    }

    package func pendingApproval(matching requestID: AgentApprovalRequestID) -> AgentApprovalRequest? {
        pendingApprovals.first { $0.requestID == requestID }
    }

    @discardableResult
    package func removePendingApproval(id: UUID) -> AgentApprovalRequest? {
        guard let index = pendingApprovals.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = pendingApprovals.remove(at: index)
        syncPendingApproval()
        return removed
    }

    @discardableResult
    package func removePendingApproval(requestID: AgentApprovalRequestID) -> AgentApprovalRequest? {
        guard let index = pendingApprovals.firstIndex(where: { $0.requestID == requestID }) else { return nil }
        let removed = pendingApprovals.remove(at: index)
        syncPendingApproval()
        return removed
    }

    @discardableResult
    package func removePendingApprovals(where predicate: (AgentApprovalRequest) -> Bool) -> [AgentApprovalRequest] {
        var removed: [AgentApprovalRequest] = []
        pendingApprovals = pendingApprovals.filter { request in
            guard predicate(request) else { return true }
            removed.append(request)
            return false
        }
        if !removed.isEmpty { syncPendingApproval() }
        return removed
    }

    package func clearPendingApprovals() {
        guard !pendingApprovals.isEmpty else { return }
        pendingApprovals.removeAll()
        syncPendingApproval()
    }

    private func syncPendingApproval() {
        let head = pendingApprovals.first
        guard pendingApproval != head else { return }
        pendingApproval = head
    }

    package var pendingCodexHookReview: AgentCodexHookReviewRequest? {
        didSet { notifyInteractionStateChanged() }
    }

    package var codexHookReviewContinuation: CheckedContinuation<Void, Error>?
    package var codexHookGateCoalescedContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    package var codexHookGateGeneration: UInt64 = 0
    package var codexHookGateAttemptToken: UUID? {
        didSet { noteMonitorObservationInputsChanged() }
    }

    package var codexHookGateDispatchOwnerToken: UUID?
    package var codexHookGateInventoryFingerprint: String?
    package var codexHookGateAudit: AgentCodexHookGateAudit? {
        didSet {
            sessionChanges.send([.presentation, .mcp])
        }
    }

    package var codexHookGateBindingMemo: CodexHookGateBindingIdentity?
    package var codexHookGateActiveBinding: CodexHookGateBindingIdentity?
    package var pendingPermissionsRequest: AgentPermissionsRequest? {
        didSet { notifyInteractionStateChanged() }
    }

    package var pendingMCPElicitationRequest: AgentMCPElicitationRequest? {
        didSet { notifyInteractionStateChanged() }
    }

    package var pendingApplyEditsReview: PendingApplyEditsReview? {
        didSet { notifyInteractionStateChanged() }
    }

    package var pendingWorktreeMergeReview: PendingWorktreeMergeReview? {
        didSet { notifyInteractionStateChanged() }
    }

    let sessionChanges = AgentRuntimeEventBroadcaster<SessionChange>()
    /// Only a mounted provider switch needs per-edit invalidation. The observing
    /// subscription owns the channel, so normal draft edits never broadcast.
    weak var switchInputChanges: AgentRuntimeEventBroadcaster<Void>?

    func notifyAttachmentStateChanged() {
        notifyStateChanged()
    }

    /// Every oversight-subsystem value this exact incarnation owns: durable Auto-wake selection, the
    /// one reserved automatic follow-up, failure suppression, per-lane snooze policy, and the
    /// target-declared waiting context. `AgentSessionOversightState` documents each field's
    /// lifetime; this is the subsystem's single mutation surface on the session.
    ///
    /// Only two transitions reach the observation signal, because only they change what an
    /// overseeing caller can see: the reserved wake appearing or clearing, and snooze *content*
    /// changing. Snooze task/token churn and the durable selection pair publish nothing here — the
    /// selection surfaces republish through their own authoritative refresh.
    package var oversight = AgentSessionOversightState() {
        willSet {
            if oversight.overseerActivation != newValue.overseerActivation {
                AgentRuntimeCatalogAdvertisementSignal.didChange()
            }
        }
        didSet {
            oversightSnoozeDeadlineTask = oversight.snoozeDeadlineTask
            oversightPeriodicDeadlineTask = oversight.periodicDeadlineTask
            if let retired = oldValue.overseerActivation, retired != oversight.overseerActivation {
                onOverseerActivationRetired?(self, retired)
            }
            if oldValue.hasPendingAutoWake != oversight.hasPendingAutoWake
                || oldValue.pendingAutoWakeOwnsTransportBoundary != oversight.pendingAutoWakeOwnsTransportBoundary
                || oldValue.autoWakeSnoozes != oversight.autoWakeSnoozes
            {
                noteMonitorObservationInputsChanged()
            } else if pendingHandoff.providerSwitchDelivery == .sending,
                      oldValue.preparingHandoverWakeID != oversight.preparingHandoverWakeID
            {
                emitMonitorObservationSignal()
            }
            if oldValue.claudeContextAutoWakeHold != oversight.claudeContextAutoWakeHold {
                notifyBannerStateChanged()
            }
        }
    }

    // Nonisolated deinit can cancel these Sendable handles without reading the
    // actor-bound observation state. Only oversight.didSet updates them.
    private var oversightSnoozeDeadlineTask: Task<Void, Never>?
    private var oversightPeriodicDeadlineTask: Task<Void, Never>?

    package func invalidatePeriodicIdleSpanIfLocallyBlocked() {
        guard oversight.periodicIdleSince != nil,
              !AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(self) else { return }
        oversight.invalidatePeriodicIdleSpan()
    }

    package var queuedUserInputRequests: [AgentRequestUserInputRequest] = []
    package var queuedMCPElicitationRequests: [AgentMCPElicitationRequest] = []
    package var askUserContinuation: CheckedContinuation<AgentAskUserResponse, Error>?
    package var askUserTimeoutTask: Task<Void, Never>?
    package var askUserDeadline: DomainInteractionBroker.Deadline?
    package var pendingAskUserTimeoutGeneration: UInt64 = 0
    package var hasPendingQuestionUI: Bool {
        pendingAskUser != nil || pendingUserInputRequest != nil || pendingMCPElicitationRequest != nil
    }

    package var applyEditsApprovalSubscriptionID: UUID?
    package var applyEditsApprovalSubscriptionTask: Task<Void, Never>?
    package var worktreeMergeReviewWait: AgentWorktreeMergeReviewWait?

    /// External MCP control attachment. Its presence and effective task label determine whether this
    /// exact session may act as an oversight observer.
    package var mcpControlContext: AgentMCPControlContext? {
        didSet {
            if mcpControlContext != nil { oversight.overseerActivation = nil }
            guard oldValue?.taskLabelKind != mcpControlContext?.taskLabelKind
                || (oldValue == nil) != (mcpControlContext == nil)
            else {
                return
            }
            AgentSessionLinkCandidateReadinessSignal.didChange()
        }
    }

    package var mcpStateObservationCancellable: AgentRuntimeSubscription?
    package var mcpControlCleanupTask: Task<Void, Never>?
    package var mcpControlActivationGeneration: UInt64 = 0
    private var mcpControlPreparationHolds: [UUID: AgentSessionRestorationBindingToken] = [:]
    package private(set) var codexComputerUseOwnershipTransitionHolds: Set<UUID> = []
    package var codexComputerUseRevocationDepth = 0

    /// The domain registration can change before MCP control or its next epoch becomes visible.
    /// Keep that preparation busy for cleanup only while this exact binding owns it.
    package func holdMCPControlPreparation(for binding: AgentSessionRestorationBindingToken) -> SessionAction {
        let token = UUID()
        mcpControlPreparationHolds[token] = binding
        return { [weak self] in self?.mcpControlPreparationHolds.removeValue(forKey: token) }
    }

    /// A scoped eligibility fence, not link authority. Independent ownership transitions cannot
    /// release each other's hold, and a rebound endpoint still releases its captured session.
    package func holdCodexComputerUseAdmission() -> SessionAction {
        let token = UUID()
        codexComputerUseOwnershipTransitionHolds.insert(token)
        return { [weak self] in self?.codexComputerUseOwnershipTransitionHolds.remove(token) }
    }

    package var mcpFollowUpRunPendingUpdatedAt: Date?
    /// The self-relocation lease only. Any direct setter transfers ownership away from old cleanup.
    package var selfWorktreeRelocationFollowUpOwner: UUID?
    package var mcpFollowUpRunPending: Bool = false {
        didSet {
            selfWorktreeRelocationFollowUpOwner = nil
            // A direct write transfers the pending flag, even when the value stays true.
            runLifecycle.invalidateQueuedFollowUpReservation()
            if oldValue != mcpFollowUpRunPending {
                mcpFollowUpRunPendingUpdatedAt = Date()
                noteMonitorObservationInputsChanged()
            }
        }
    }

    package var isMCPInstructionDispatchInProgress: Bool = false
    /// Whether this session was originally created by an MCP client.
    package var isMCPOriginated: Bool = false {
        didSet {
            if isMCPOriginated { oversight.overseerActivation = nil }
            if oldValue != isMCPOriginated { AgentSessionLinkCandidateReadinessSignal.didChange() }
        }
    }

    /// Lifetime classification for sessions created, controlled, parented, or pending activation through MCP.
    /// A nonzero activation generation remains authoritative after live control is released.
    package var isMCPRelated: Bool {
        parentSessionID != nil
            || mcpControlContext != nil
            || isMCPOriginated
            || mcpControlActivationGeneration != 0
    }

    /// Persisted logical-root to worktree bindings for this Agent session.
    package var worktreeBindings: [AgentSessionWorktreeBinding] = [] {
        willSet { if newValue != worktreeBindings { withdrawStartupCatalog() } }
    }

    /// Persisted resumable worktree-merge operations for this Agent session.
    package var worktreeMergeOperations: [AgentSessionWorktreeMergeOperation] = []
    /// Permission profile for the current session. Set to `.mcpSafeDefaults`
    /// when MCP control is active, `.userConfigured` otherwise.
    package var permissionProfileStorage: AnyHashable? {
        didSet {
            if permissionProfileStorage != oldValue { permissionProfileDidChange?() }
        }
    }

    package var permissionProfileDidChange: (() -> Void)?
    package var antigravityPermissionUpdateID: UUID?

    package typealias PendingInstruction = AgentRunPendingInstruction

    /// An ACP fallback handed to the scheduled-start task but not yet accepted by a provider.
    /// Stop owns every queued local recovery payload until that start is accepted or withdrawn.
    package typealias ScheduledACPFollowUp = AgentScheduledACPFollowUp

    package var scheduledACPFollowUp: ScheduledACPFollowUp?

    /// Instruction queue for when user sends while agent is not waiting (shared across all runners)
    package var pendingInstructions: [PendingInstruction] = [] {
        didSet {
            if oldValue.count != pendingInstructions.count {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    package let codexSteerAckTracker = CodexSteerAckTracker()

    package enum ClaudeSteeringDeliveryMode: Equatable {
        case legacyInterrupt
        case cooperativeNext(controllerID: ObjectIdentifier)
    }

    /// Claude-only steering queue — carries draft text for restoration on cancel/failure
    package struct ClaudeSteeringInstruction: Equatable, Identifiable {
        package let id: UUID
        /// The Claude run this steering message was queued against.
        package let targetRunID: UUID?
        /// The Claude runner attempt this steering message was queued against.
        package let targetRunAttemptID: UUID?
        package let deliveryMode: ClaudeSteeringDeliveryMode
        /// The text we actually send to the provider (may include workflow wrapping, etc.)
        package let providerText: String
        package let attachments: [AgentFileAttachment]
        package let taggedFileAttachments: [AgentTaggedFileAttachment]
        /// The original user-typed text to restore into the composer on failure/cancel.
        package let draftText: String
        /// The optimistic user bubble we appended (for potential removal on failure).
        package let optimisticUserItemID: UUID?
        package let createdAt: Date
        /// Claude turn completions protected by this accepted steering instruction.
        package var supersedingProtectedTurnIDs: Set<UUID> = []
        package var skipsSlashExpansion = false
        /// Provider-only list after read-only composer preparation; original chips remain recoverable.
        package var providerTaggedFileAttachments: [AgentTaggedFileAttachment]?
        /// Managed input keeps the exact admitted writer/resource generation until its write.
        package var runtimeInputAdmission: AgentProviderInputAdmission?

        package init(
            id: UUID,
            targetRunID: UUID?,
            targetRunAttemptID: UUID?,
            deliveryMode: ClaudeSteeringDeliveryMode = .legacyInterrupt,
            providerText: String,
            attachments: [AgentFileAttachment],
            taggedFileAttachments: [AgentTaggedFileAttachment],
            draftText: String,
            optimisticUserItemID: UUID?,
            createdAt: Date,
            supersedingProtectedTurnIDs: Set<UUID> = [],
            skipsSlashExpansion: Bool = false,
            providerTaggedFileAttachments: [AgentTaggedFileAttachment]? = nil,
            runtimeInputAdmission: AgentProviderInputAdmission? = nil
        ) {
            self.id = id
            self.targetRunID = targetRunID
            self.targetRunAttemptID = targetRunAttemptID
            self.deliveryMode = deliveryMode
            self.providerText = providerText
            self.attachments = attachments
            self.taggedFileAttachments = taggedFileAttachments
            self.draftText = draftText
            self.optimisticUserItemID = optimisticUserItemID
            self.createdAt = createdAt
            self.supersedingProtectedTurnIDs = supersedingProtectedTurnIDs
            self.skipsSlashExpansion = skipsSlashExpansion
            self.providerTaggedFileAttachments = providerTaggedFileAttachments
            self.runtimeInputAdmission = runtimeInputAdmission
        }

        package var isCooperative: Bool {
            if case .cooperativeNext = deliveryMode { return true }
            return false
        }
    }

    /// Attempt-owned cooperative steering settlement holds, keyed by steering instruction ID.
    /// Held from queue acceptance across preparation/dequeue/write until either the cooperative
    /// turn UUID is registered in `claudeExpectedTurnIDs` (inside inbox input handoff) or the
    /// instruction/attempt is retired.
    package private(set) var claudeCooperativeSettlementHolds: (attemptID: UUID, holdIDs: Set<UUID>)?

    package func acquireClaudeCooperativeSettlementHold(id: UUID, attemptID: UUID) {
        guard activeRunAttemptID == attemptID else { return }
        if var current = claudeCooperativeSettlementHolds, current.attemptID == attemptID {
            current.holdIDs.insert(id)
            claudeCooperativeSettlementHolds = current
        } else {
            claudeCooperativeSettlementHolds = (attemptID, [id])
        }
    }

    @discardableResult
    package func releaseClaudeCooperativeSettlementHold(id: UUID, attemptID: UUID) -> Bool {
        guard var current = claudeCooperativeSettlementHolds, current.attemptID == attemptID else {
            return false
        }
        let removed = current.holdIDs.remove(id) != nil
        if current.holdIDs.isEmpty {
            claudeCooperativeSettlementHolds = nil
        } else {
            claudeCooperativeSettlementHolds = current
        }
        return removed
    }

    package func clearClaudeCooperativeSettlementHolds(for attemptID: UUID? = nil) {
        if let attemptID {
            if claudeCooperativeSettlementHolds?.attemptID == attemptID {
                claudeCooperativeSettlementHolds = nil
            }
        } else {
            claudeCooperativeSettlementHolds = nil
        }
    }

    package func hasActiveClaudeCooperativeSettlementHolds(for attemptID: UUID? = nil) -> Bool {
        guard let targetAttemptID = attemptID ?? activeRunAttemptID,
              let current = claudeCooperativeSettlementHolds,
              current.attemptID == targetAttemptID
        else {
            return false
        }
        return !current.holdIDs.isEmpty
    }

    package var pendingClaudeSteeringInstructions: [ClaudeSteeringInstruction] = [] {
        didSet {
            if oldValue.count != pendingClaudeSteeringInstructions.count {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Claude turn IDs whose terminal events should be treated as superseded by accepted steering.
    package var claudeSupersedingProtectedTurnIDs: Set<UUID> = []
    /// One installed queue drain. Its identity survives cancellation so an old continuation
    /// cannot clear or recover work belonging to a replacement flush.
    package typealias ClaudeSteeringFlushTask = AgentClaudeSteeringFlushTask

    /// Task that drains `pendingClaudeSteeringInstructions` one-by-one, waiting for MCP tool idle between each.
    package var claudeSteeringFlushTask: ClaudeSteeringFlushTask?

    /// ACP steering queue — carries text accepted for serialized live steering.
    package typealias ACPSteeringManagedContext = AgentACPSteeringManagedContext

    package struct ACPSteeringInstruction: Identifiable {
        package let id: UUID
        /// The ACP process run this steering message was queued against.
        package let targetRunID: UUID?
        /// The ACP runner attempt this steering message was queued against.
        package let targetRunAttemptID: UUID?
        /// The steering text we actually send to the provider (may include workflow wrapping, etc.)
        package let providerText: String
        package let attachments: [AgentFileAttachment]
        package let taggedFileAttachments: [AgentTaggedFileAttachment]
        /// The original user-typed text to restore into the composer on failure/cancel.
        package let draftText: String
        /// The optimistic user bubble we appended (for potential removal on failure).
        package let optimisticUserItemID: UUID?
        package let createdAt: Date
        package var managed: ACPSteeringManagedContext?
        package var skipsSlashExpansion = false
        /// Provider-only list after read-only composer preparation; original chips remain recoverable.
        package var providerTaggedFileAttachments: [AgentTaggedFileAttachment]?
        /// Managed input keeps the exact admitted writer/resource generation until its write.
        package var runtimeInputAdmission: AgentProviderInputAdmission?

        package init(
            id: UUID,
            targetRunID: UUID?,
            targetRunAttemptID: UUID?,
            providerText: String,
            attachments: [AgentFileAttachment],
            taggedFileAttachments: [AgentTaggedFileAttachment],
            draftText: String,
            optimisticUserItemID: UUID?,
            createdAt: Date,
            managed: ACPSteeringManagedContext? = nil,
            skipsSlashExpansion: Bool = false,
            providerTaggedFileAttachments: [AgentTaggedFileAttachment]? = nil,
            runtimeInputAdmission: AgentProviderInputAdmission? = nil
        ) {
            self.id = id
            self.targetRunID = targetRunID
            self.targetRunAttemptID = targetRunAttemptID
            self.providerText = providerText
            self.attachments = attachments
            self.taggedFileAttachments = taggedFileAttachments
            self.draftText = draftText
            self.optimisticUserItemID = optimisticUserItemID
            self.createdAt = createdAt
            self.managed = managed
            self.skipsSlashExpansion = skipsSlashExpansion
            self.providerTaggedFileAttachments = providerTaggedFileAttachments
            self.runtimeInputAdmission = runtimeInputAdmission
        }
    }

    /// Lifecycle disposal withdraws only rows from the exact binding that accepted the steer.
    /// A queued-follow-up receipt is already settled and no longer lives in this steering queue.
    package func settlePendingManagedACPSteeringAsNotAccepted() {
        let pending = pendingACPSteeringInstructions
        let inFlightUnwritten: [ACPSteeringInstruction] = if let batch = acpSteeringAttemptLedger?.inFlight,
                                                             batch.writeReceipt.tryRevokeBeforeWrite()
        {
            batch.entries
        } else {
            []
        }
        acpSteeringAttemptLedger?.closeWithoutClaimingLocalDrafts(reason: "session.lifecycleDisposal")
        acpSteeringAttemptLedger = nil
        for instruction in inFlightUnwritten + pending {
            guard let managed = instruction.managed else { continue }
            let candidate = managed.endpoint
            if tabID == candidate.tabID,
               activeAgentSessionID == candidate.sessionID,
               persistentSessionBindingIdentity?.generation == candidate.persistentBindingGeneration,
               bindingTransitionGeneration == candidate.bindingTransitionGeneration,
               let index = items.firstIndex(where: {
                   $0.id == managed.attributedItemID
                       && $0.crossSessionAttribution == managed.attribution
               })
            {
                _ = removeItem(at: index)
            }
            managed.sink.resolve(.notAccepted(
                message: "The ACP steer was withdrawn before the provider accepted it."
            ))
        }
    }

    package func admitsManagedACPSteering(_ managed: ACPSteeringManagedContext) -> Bool {
        guard managed.liveness?().permitsDelivery != false else { return false }
        let endpoint = managed.endpoint
        return tabID == endpoint.tabID
            && activeAgentSessionID == endpoint.sessionID
            && persistentSessionBindingIdentity?.generation == endpoint.persistentBindingGeneration
            && bindingTransitionGeneration == endpoint.bindingTransitionGeneration
            && !bindingTransitionInProgress
            && items.contains {
                $0.id == managed.attributedItemID && $0.crossSessionAttribution == managed.attribution
            }
    }

    package var acpSteeringAttemptLedger: AgentACPSteeringAttemptLedger?
    package var pendingACPSteeringInstructions: [ACPSteeringInstruction] = [] {
        didSet {
            if oldValue.count != pendingACPSteeringInstructions.count {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Task that drains `pendingACPSteeringInstructions` one-by-one, waiting for MCP tool idle between each.
    package var acpSteeringFlushTask: Task<Void, Never>?
    /// Identifies the owner so a cancelled old flush cannot clear a successor task on unwind.
    package var acpSteeringFlushID: UUID?

    /// Number of upcoming turnCompleted events that should be treated as intermediate
    /// because we successfully queued a follow-up prompt during the same run.
    package var pendingSupersedingTurnCompletionsUpdatedAt: Date?
    package var pendingSupersedingTurnCompletions: Int = 0 {
        didSet {
            if oldValue != pendingSupersedingTurnCompletions {
                pendingSupersedingTurnCompletionsUpdatedAt = Date()
            }
        }
    }

    // Source compatibility only. Turn storage and its value vocabulary live with the Codex runtime.
    package typealias CodexPendingAuthRetryTurn = CodexTurnRuntimeState.PendingAuthRetryTurn
    package typealias CodexTurnKind = CodexTurnRuntimeState.TurnKind
    package typealias CodexHookGateBindingIdentity = CodexTurnRuntimeState.HookGateBindingIdentity
    package typealias CodexAuthoritativeTurnIdentity = CodexTurnRuntimeState.AuthoritativeTurnIdentity
    package typealias CodexAnonymousTurnLiveness = CodexTurnRuntimeState.AnonymousTurnLiveness
    package typealias CodexFallbackOrigin = CodexTurnRuntimeState.FallbackOrigin
    package typealias CodexDispatchSerialGate = CodexTurnRuntimeState.DispatchSerialGate
    package typealias CodexFallbackReason = CodexTurnRuntimeState.FallbackReason
    package typealias CodexFallbackSubmissionContext = CodexTurnRuntimeState.FallbackSubmissionContext
    package typealias CodexFallbackBlockingTurn = CodexTurnRuntimeState.FallbackBlockingTurn
    package typealias CodexPendingSteerLifecycleReconciliation = CodexTurnRuntimeState.PendingSteerLifecycleReconciliation
    package typealias CodexFallbackQueueState = CodexTurnRuntimeState.FallbackQueueState
    package typealias CodexFallbackQueueEntry = CodexTurnRuntimeState.FallbackQueueEntry

    package let codexTurnState = CodexTurnRuntimeState()

    package var codexPendingTurnKind: CodexTurnKind? {
        get { codexTurnState.pendingTurnKind }
        set { codexTurnState.pendingTurnKind = newValue }
    }

    package var codexPendingAuthRetryTurn: CodexPendingAuthRetryTurn? {
        get { codexTurnState.pendingAuthRetryTurn }
        set { codexTurnState.pendingAuthRetryTurn = newValue }
    }

    package var codexAuthoritativeActiveTurn: CodexAuthoritativeTurnIdentity? {
        get { codexTurnState.authoritativeActiveTurn }
        set { codexTurnState.authoritativeActiveTurn = newValue }
    }

    package var codexAnonymousActiveTurn: CodexAnonymousTurnLiveness? {
        get { codexTurnState.anonymousActiveTurn }
        set { codexTurnState.anonymousActiveTurn = newValue }
    }

    package var codexRoutingObservedTurnID: String? {
        get { codexTurnState.routingObservedTurnID }
        set { codexTurnState.routingObservedTurnID = newValue }
    }

    package var codexPendingSteerLifecycleReconciliation: CodexPendingSteerLifecycleReconciliation? {
        get { codexTurnState.pendingSteerLifecycleReconciliation }
        set { codexTurnState.pendingSteerLifecycleReconciliation = newValue }
    }

    package var codexFallbackQueue: [CodexFallbackQueueEntry] {
        get { codexTurnState.fallbackQueue }
        set { codexTurnState.fallbackQueue = newValue }
    }

    package var codexFallbackDispatchInFlight: CodexFallbackQueueEntry? {
        get { codexTurnState.fallbackDispatchInFlight }
        set { codexTurnState.fallbackDispatchInFlight = newValue }
    }

    package var codexFallbackHookGateOwnerBlocker: CodexFallbackBlockingTurn? {
        get { codexTurnState.fallbackHookGateOwnerBlocker }
        set { codexTurnState.fallbackHookGateOwnerBlocker = newValue }
    }

    package var codexFallbackPumpTask: Task<Void, Never>? {
        get { codexTurnState.fallbackPumpTask }
        set { codexTurnState.fallbackPumpTask = newValue }
    }

    package var codexFallbackSuccessorRetryTask: Task<Void, Never>? {
        get { codexTurnState.fallbackSuccessorRetryTask }
        set { codexTurnState.fallbackSuccessorRetryTask = newValue }
    }

    package var codexFallbackSuccessorDispatchTask: Task<Void, Never>? {
        get { codexTurnState.fallbackSuccessorDispatchTask }
        set { codexTurnState.fallbackSuccessorDispatchTask = newValue }
    }

    package var codexDispatchSerialGate: CodexDispatchSerialGate {
        codexTurnState.dispatchSerialGate
    }

    /// Instruction steering coordination state
    package var instructionWait: AgentInstructionWait? {
        didSet { noteMonitorObservationInputsChanged() }
    }

    /// Read-only projections; installation, consumption and cleanup own the exact wait record.
    package var instructionContinuation: CheckedContinuation<UserInstructionResponse, Error>? {
        instructionWait?.continuation
    }

    package var instructionTimeoutTask: Task<Void, Never>? {
        instructionWait?.timeoutTask
    }

    package var instructionWaitID: UUID? {
        instructionWait?.id
    }

    /// Agent run — transient run-attempt lifecycle/settlement state is owned by
    /// the extracted `AgentRunAttemptLifecycle` facade. Run identity is
    /// read-only here; mutation happens only through the named operations
    /// below (`installRunID`, `clearRunID(ifCurrent:)`) or the
    /// host-authoritative `AgentModeProcessRunIdentity.clearProcessRunID(for:)`.
    package let runLifecycle = AgentRunAttemptLifecycle()
    package var linkStartedAttempt: AgentSessionLinkStartedAttempt?

    package var runID: UUID? {
        runLifecycle.currentRunID
    }

    /// Installs the provider process run identity for a starting or resumed
    /// run. The installing path owns the identity until it is cleared.
    package func installRunID(_ runID: UUID) {
        runLifecycle.installRunID(runID)
    }

    /// Clears the run ID only when it still matches the caller's run, so a
    /// stale cleanup cannot clear a successor run's identity.
    @discardableResult
    package func clearRunID(ifCurrent runID: UUID) -> Bool {
        runLifecycle.clearRunID(ifCurrent: runID)
    }

    package var activeRunOwnership: AgentRunOwnership? {
        runLifecycle.activeOwnership
    }

    package var activeRunAttemptID: UUID? {
        activeRunOwnership?.attemptID
    }

    /// Acceptance installs this before provider branching. It only forwards an observational wake.
    package var observerWaitRelease: (runID: UUID?, attemptID: UUID?, task: Task<Void, Never>)?

    package func awaitObserverWaitRelease(runID: UUID, runAttemptID: UUID?) async throws {
        try Task.checkCancellation()
        guard self.runID == runID, activeRunAttemptID == runAttemptID else { throw CancellationError() }
        while let release = observerWaitRelease,
              release.runID == runID, release.attemptID == runAttemptID
        {
            await release.task.value
            try Task.checkCancellation()
            guard self.runID == runID, activeRunAttemptID == runAttemptID else { throw CancellationError() }
            // Input accepted during this suspension installs a newer forwarding barrier.
            if observerWaitRelease?.task == release.task { break }
        }
        try Task.checkCancellation()
        guard self.runID == runID, activeRunAttemptID == runAttemptID else { throw CancellationError() }
    }

    package var activeRunLiveness: AgentRunLivenessSnapshot? {
        runLifecycle.liveness
    }

    package var provider: HeadlessAgentProvider?
    package var agentTask: Task<Void, Never>? {
        didSet {
            // Latch the actual producer synchronously, while its exact composer admission is held.
            // ACP may install this after cancellation during awaited startup: the tombstone still
            // owns that exact composer claim. Sampling after start could capture a rebound user's task.
            guard let agentTask, var attempt = oversight.pendingAutoWake,
                  attempt.isPeriodic,
                  attempt.phase == .preparingDispatch || attempt.phase == .cancelledBeforeDispatch,
                  attempt.periodicProducerTask == nil,
                  let submissionID = attempt.periodicComposerAttemptID,
                  activeComposerSubmitAttempt?.id == submissionID else { return }
            attempt.periodicProducerTask = agentTask
            oversight.pendingAutoWake = attempt
        }
    }

    // Settings (per-tab)

    package var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            // Usage recorded under another provider must never be reported as this provider's load.
            if selectedAgent != oldValue {
                withdrawStartupCatalog()
                withdrawDirectSends()
                selectedClaudeEffortRaw = nil
                // The cap came from the previous provider's process; the next process reports its own.
                claudeAutoCompactWindowTokens = nil
                batchingContextVouchSignals {
                    vouchedContextCount = nil
                    vouchedContextWindow = nil
                }
                reconcileContextWindowForIdentity(self)
                notifyBannerStateChanged()
            }
        }
    }

    package var selectedModelRaw: String = AgentModelDefaults.defaultModelRaw {
        didSet {
            // A different model can have a different window; wait for its own report.
            if selectedModelRaw != oldValue {
                if selectedAgent.usesClaudeTooling,
                   let effort = ClaudeModelSpecifier(raw: selectedModelRaw).explicitEffortLevel
                {
                    selectedClaudeEffortRaw = effort.rawValue
                }
                batchingContextVouchSignals {
                    vouchedContextCount = nil
                    vouchedContextWindow = nil
                }
                reconcileContextWindowForIdentity(self)
                notifyBannerStateChanged()
            }
        }
    }

    /// Recompute an existing window immediately when its model or provider changes.
    private let reconcileContextWindowForIdentity: @MainActor (AgentTabSession) -> Void

    package var selectedReasoningEffortRaw: String? {
        didSet {
            if oldValue != selectedReasoningEffortRaw { switchInputChanges?.send(()) }
        }
    }

    /// Session-owned Claude effort; shared preferences only seed a missing selection.
    package var selectedClaudeEffortRaw: String? {
        didSet {
            if oldValue != selectedClaudeEffortRaw { switchInputChanges?.send(()) }
        }
    }

    package var persistedReasoningEffortRaw: String? {
        selectedAgent.usesClaudeTooling ? selectedClaudeEffortRaw : selectedReasoningEffortRaw
    }

    /// Capture provider request values at dispatch, without exporting this mutable host object.
    package var acpRunInput: AgentACPRunInput {
        AgentACPRunInput(
            agent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            providerSessionID: providerSessionID,
            taskLabelKind: mcpControlContext?.taskLabelKind,
            modelParameterSelections: acpModelParameterSelections
        )
    }

    package var acpModelParameterSelections: [ACPModelParameterSelection] {
        get { acpModelParameterTracker.selections }
        set { acpModelParameterTracker.selections = newValue }
    }

    package var autoEditEnabled: Bool = true
    /// Volatile ownership for an accepted explicit write. This is intentionally
    /// separate from durable selections so stale asynchronous rollbacks cannot
    /// overwrite a newer selection, including a normalized no-op write.
    package func recordAcceptedACPModelParameterWrite(_ selections: [ACPModelParameterSelection]) {
        acpModelParameterTracker.recordAcceptedWrite(selections)
    }

    package func acpModelParameterSelectionRevision(for identity: ACPModelParameterIdentity) -> UInt64 {
        acpModelParameterTracker.revision(for: identity)
    }

    /// Provider session ID for resumption (e.g., Claude CLI session_id)
    package var providerSessionID: String? {
        didSet {
            if providerSessionID != oldValue, selectedAgent == .claudeCode {
                invalidateClaudeWakeUsage(includingWindow: true)
            }
            let hold = oversight.claudeContextAutoWakeHold
            if (providerSessionID == nil) != (oldValue == nil)
                || hold?.blocks(provider: selectedAgent, conversationID: oldValue) != hold?.blocks(provider: selectedAgent, conversationID: providerSessionID)
            {
                notifyBannerStateChanged()
            }
        }
    }

    /// The conversation whose current high-pressure episode already received maintenance.
    /// Retired only by measured headroom or replaced by evidence for another conversation.
    package var claudeWakeCompactionSpentConversation: String? {
        didSet {
            if claudeWakeCompactionSpentConversation != oldValue { isDirty = true }
        }
    }

    /// Only an actual provider compact boundary advances this (not a `compacting` status).
    package var claudeCompactBoundaryID: UUID?

    /// A successful compact must not start a compact/wake loop if the conversation refills.
    package var claudeOverflowRecoveryAttemptedConversation: String?

    package var activeClaudeContextAutoWakeHold: ClaudeContextAutoWakeHold? {
        guard let hold = oversight.claudeContextAutoWakeHold,
              hold.blocks(provider: selectedAgent, conversationID: providerSessionID) else { return nil }
        return hold
    }

    package var claudeContextBlocksAutoWake: Bool {
        activeClaudeContextAutoWakeHold != nil || pendingHandoff.awaitsLocalClaudeOverflowInput
    }

    /// Recovery may release only the hold it actually repaired.
    @discardableResult
    package func clearClaudeContextAutoWakeHold(matching hold: ClaudeContextAutoWakeHold) -> Bool {
        guard oversight.claudeContextAutoWakeHold == hold else { return false }
        oversight.claudeContextAutoWakeHold = nil
        noteMonitorObservationInputsChanged()
        return true
    }

    package var providerCleanupHandle: ProviderConversationCleanupHandle?
    package var subscriptionAccountBinding: AgentSessionSubscriptionBinding = .legacy
    package var providerTokenUsageByTurn: [AgentTokenUsagePersist] = []
    package var automationTurnAudit: [AgentAutomationTurnAudit] = []

    package func updateAutomationAudit(
        turnID: UUID,
        _ update: (inout AgentAutomationTurnAudit) -> Void
    ) {
        guard let index = automationTurnAudit.lastIndex(where: { $0.turnID == turnID }) else { return }
        update(&automationTurnAudit[index])
        isDirty = true
    }

    package func appendAutomationAudit(_ record: AgentAutomationTurnAudit) {
        automationTurnAudit.append(record)
        automationTurnAudit = AgentAutomationTurnAudit.retain(automationTurnAudit)
        isDirty = true
    }

    package var pendingNonCodexUserInputTokenQueue: [Int] = []
    package var activeNonCodexTurnTokenAccumulator: AgentNonCodexTurnTokenAccumulator?

    package func beginProviderInitiatedTurnAccounting() {
        invalidateClaudeWakeUsage()
        activeNonCodexTurnTokenAccumulator = .init()
    }

    // Codex native session identifiers and metadata
    package var codexConversationID: String?
    package var codexRolloutPath: String?
    package var codexModel: String?
    package var codexReasoningEffort: String?
    package var codexContextUsage: AgentContextUsage? {
        didSet { notifyStateChanged() }
    }

    package var contextUsageSnapshot: ContextUsageSnapshot? {
        didSet {
            if contextUsageSnapshot == nil {
                batchingContextVouchSignals {
                    vouchedContextCount = nil
                    vouchedContextWindow = nil
                }
            } else if contextUsageSnapshot?.used == nil {
                // No stored count is left for a vouch to describe.
                vouchedContextCount = nil
            }
            notifyStateChanged()
        }
    }

    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` from the running Claude-native process's launch
    /// environment, as reported by its runtime init. Not persisted: each launch reports it again.
    /// Cleared when the provider changes or the conversation resets, because it describes one process.
    /// A model switch keeps it: the process and its launch environment stay the same.
    package var claudeAutoCompactWindowTokens: Int? {
        get { contextUsageState.claudeAutoCompactWindowTokens }
        set { contextUsageState.claudeAutoCompactWindowTokens = newValue }
    }

    /// The model's own context capacity as the provider last reported it, before any auto-compact
    /// cap. Persisted with the provider and model it describes.
    package var contextWindowCapacity: AgentContextWindowCapacity? {
        get { contextUsageState.contextWindowCapacity }
        set { contextUsageState.contextWindowCapacity = newValue }
    }

    package var contextCompactedAt: Date? {
        get { contextUsageState.contextCompactedAt }
        set {
            let oldValue = contextUsageState.contextCompactedAt
            contextUsageState.contextCompactedAt = newValue
            // A compaction invalidates the count; the window is unchanged.
            if newValue != oldValue {
                vouchedContextCount = nil
                oracleBackgroundAwareness.resetContext()
            }
        }
    }

    /// A context figure and the provider whose own live usage report produced it.
    package typealias ContextUsageVouch = AgentContextUsageVouch

    /// The context count and window the selected provider's own live usage reports produced, for
    /// session-link oversight only (the context ring is unaffected). A stored figure is reported only
    /// while it equals its vouch, so any later write with a different value invalidates it. A provider
    /// change clears both, a compaction clears the count, and clearing the usage clears both. Not
    /// persisted, so restored figures are never reported as current load.
    package var vouchedContextCount: ContextUsageVouch? {
        get { contextUsageState.vouchedContextCount }
        set {
            if contextUsageState.setVouchedContextCount(newValue) {
                noteMonitorObservationInputsChanged()
            }
            selfCompactNativeCompletion?.noteVouchedContextCount(newValue?.tokens)
        }
    }

    package var vouchedContextWindow: ContextUsageVouch? {
        get { contextUsageState.vouchedContextWindow }
        set {
            if contextUsageState.setVouchedContextWindow(newValue) {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// How the report that vouched the count obtained it: `exact` for a reported occupancy count,
    /// `bestEffort` for a prompt-count fallback.
    package var vouchedContextCountConfidence: ContextUsageSnapshotConfidence? {
        get { contextUsageState.vouchedContextCountConfidence }
        set { contextUsageState.vouchedContextCountConfidence = newValue }
    }

    package var contextVouchSignalBatchDepth: Int {
        get { contextUsageState.contextVouchSignalBatchDepth }
        set { contextUsageState.contextVouchSignalBatchDepth = newValue }
    }

    package var contextVouchSignalPending: Bool {
        get { contextUsageState.contextVouchSignalPending }
        set { contextUsageState.contextVouchSignalPending = newValue }
    }

    /// The model epoch an ACP `usage_update` occupancy report belongs to, marked for the current
    /// turn only. Consumed at turn finalization and cleared when a turn begins; kept on the session
    /// so it can never outlive or be inherited across session objects.
    package typealias ContextOccupancyEpoch = AgentContextOccupancyEpoch

    package var acpOccupancyReportThisTurn: ContextOccupancyEpoch? {
        get { contextUsageState.acpOccupancyReportThisTurn }
        set { contextUsageState.acpOccupancyReportThisTurn = newValue }
    }

    /// Bumped by every write to `vouchedContextCount`, including a withdrawal that leaves it `nil`, so
    /// a restore can prove no report touched the count since it was withdrawn.
    package var contextCountVouchRevision: UInt64 {
        get { contextUsageState.contextCountVouchRevision }
        set { contextUsageState.contextCountVouchRevision = newValue }
    }

    /// True while an overseer-requested compaction turn runs on a runtime without a verified
    /// compaction signal (ACP). Its billed prompt count describes the pre-compaction context, so
    /// only an occupancy report may vouch for a count until the turn ends.
    package var contextCountVouchAwaitsOccupancyReport: Bool {
        get { contextUsageState.contextCountVouchAwaitsOccupancyReport }
        set { contextUsageState.contextCountVouchAwaitsOccupancyReport = newValue }
    }

    /// When an ACP compaction that ended its turn instantly (fire-and-forget) stops being protected.
    ///
    /// Until then the provider may still be compacting in the background, where the session's next
    /// prompt cancels the work. Delivery readiness, the published `idle_for_send`, and every
    /// automatic wake treat the session as busy for the whole span. Its own user can still start
    /// a turn. Every transition, including expiry, publishes an observation change to waiters.
    package var acpBackgroundCompactionSettlesAt: Date? {
        didSet {
            if oldValue != acpBackgroundCompactionSettlesAt {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    package var acpBackgroundCompactionSettleTask: Task<Void, Never>?

    package var codexNeedsReconnect: Bool = false
    package var codexNativeStartupDisposition: AgentCodexNativeStartupDisposition?
    package var codexResumeTimeoutState: AgentCodexResumeTimeoutState = .init()
    // Like resume timeout accounting, this is session-scoped. A changed reference can resume;
    // repeated attempts against the same oversized reference must not spawn another process.
    package var codexOversizedResumeTarget: AgentCodexOversizedResumeTarget?
    package var codexToolPreferencesGeneration: Int = 0
    package var codexControllerHandle: (any AgentCodexControllerHandle)? {
        didSet {
            let oldIdentity = oldValue.map { ObjectIdentifier($0) }
            let newIdentity = codexControllerHandle.map { ObjectIdentifier($0) }
            guard oldIdentity != newIdentity else { return }
            resetCodexHookGateBinding()
            codexControllerGeneration = UUID()
            codexAuthoritativeActiveTurn = nil
            codexAnonymousActiveTurn = nil
            codexRoutingObservedTurnID = nil
            // A replaced controller can never deliver the lifecycle of a turn the previous
            // one accepted, so a surviving blocker would gate the fallback pump on an event
            // that is never coming. Disposition of the entries themselves belongs to the
            // coordinator, which retires the queue with the controller.
            codexFallbackHookGateOwnerBlocker = nil
        }
    }

    package private(set) var codexControllerGeneration = UUID()
    /// The open session-link catalog-repair cycle, if any: the controller generation a stuck
    /// catalog projection was observed against.
    ///
    /// `nil` is no cycle. Otherwise `cycle.state(currentControllerGeneration:)` says whether this
    /// cycle's single controller replacement is still owed or was already spent by an unrelated
    /// reconnect; see `AgentSessionLinkCodexCatalogRepair.Cycle` for why a generation rather than a
    /// Boolean is what makes that distinction expressible.
    ///
    /// Only five paths write `nil`, and all of them mean the cycle is over rather than spent: an
    /// exact current positive catalog, exact outbound loss, a provider switch away from `.codexExec`,
    /// the tool being disabled before the cycle was spent, and the stranded-run recovery that
    /// retires a run whose consuming reconnect left no controller behind. It must never be cleared
    /// from `codexController.didSet` or generic controller teardown.
    ///
    /// Never persisted: it describes a live process-local controller generation.
    package var codexSessionLinkCatalogRepairCycle: AgentSessionLinkCodexCatalogRepair.Cycle?
    /// Nil follows Settings. Keep unknown future presets intact through a load/save cycle.
    package var codexContextWindowSelectionRaw: String?
    package var codexContextWindowSelection: CodexContextWindowPreferences.Selection? {
        get { codexContextWindowSelectionRaw.flatMap(CodexContextWindowPreferences.Selection.init(rawValue:)) }
        set { codexContextWindowSelectionRaw = newValue?.rawValue }
    }

    /// How the current Codex conversation's base instructions were chosen; persisted with the
    /// conversation identity and nil for conversations saved before it was recorded.
    package var codexInstructionMode: CodexThreadInstructionMode?

    package func clearCodexConversationIdentity() {
        codexConversationID = nil
        codexContextWindowSelection = nil
        codexWindowResumeThreadID = nil
        codexInstructionMode = nil
    }

    package func codexContextWindowForBinding(current: CodexContextWindowPreferences.Selection) -> CodexContextWindowPreferences.Selection {
        codexContextWindowSelection ?? current
    }

    /// The permission profile the current Codex controller was created with.
    /// Used to detect when MCP control changes require controller recycling.
    package var codexControllerPermissionProfileStorage: AnyHashable?
    /// The task label kind the current Codex controller was created with.
    /// Used to detect when role-specific native tool overrides require controller recycling.
    package var codexControllerTaskLabelKind: AgentTaskLabelKind?
    /// The launch/execution directory pair the current Codex controller was created with.
    /// Controller replacement key: the provider is recycled when either directory changes,
    /// e.g. when a session worktree binding moves the execution cwd.
    package var codexControllerWorkspacePaths: CodexRuntimeWorkspacePaths?
    /// Launch configuration, independent of the window later reported by the model.
    package var codexControllerContextWindow: CodexContextWindowPreferences.Selection?
    /// A window change must resume this thread even if the local transcript has no assistant rows.
    package var codexWindowResumeThreadID: String?

    package var hasResumeEligibleCodexHistory: Bool {
        items.contains { item in
            switch item.kind {
            case .assistant, .assistantInline, .toolCall, .toolResult, .system, .error, .thinking:
                true
            case .user:
                false
            }
        }
    }

    package func matchingCodexWindowResumeThreadID(_ candidate: String?) -> String? {
        guard let candidate, candidate == codexConversationID,
              !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return candidate
    }

    package var codexWindowResumeCandidateThreadID: String? {
        // A prior change may already have retired the live controller. A second
        // edit or a cold restore must not discard its mandatory resume.
        if let required = matchingCodexWindowResumeThreadID(codexWindowResumeThreadID) { return required }
        guard let threadID = codexConversationID,
              !threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (codexControllerHandle as? any CodexSessionControlling)?.hasActiveThread == true || hasResumeEligibleCodexHistory
        else { return nil }
        return threadID
    }

    package func codexResumeCandidate(
        skipResumeWhenNoPriorCodexHistory: Bool
    ) -> CodexNativeSessionController.SessionRef? {
        // Transport recovery alone cannot supply a thread ID. A saved rollout still needs
        // the controller's normal reference validation, even after a failed pre-turn start.
        guard codexRolloutPath != nil || codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              codexNeedsReconnect || (codexControllerHandle as? any CodexSessionControlling)?.hasActiveThread != true
        else { return nil }
        if skipResumeWhenNoPriorCodexHistory,
           !hasResumeEligibleCodexHistory
        {
            return nil
        }
        return CodexNativeSessionController.SessionRef(
            conversationID: codexConversationID ?? "",
            rolloutPath: codexRolloutPath,
            model: codexModel,
            reasoningEffort: codexReasoningEffort,
            instructionMode: codexInstructionMode
        )
    }

    package func codexContextWindowRequiresReconnect(defaults: UserDefaults) -> Bool {
        guard let launched = codexControllerContextWindow else { return false }
        return launched != codexContextWindowForBinding(current: CodexContextWindowPreferences.selection(defaults: defaults))
    }

    package func prepareCodexWindowChange(defaults: UserDefaults) -> Bool {
        guard codexControllerHandle == nil || codexContextWindowRequiresReconnect(defaults: defaults) else {
            if (codexControllerHandle as? any CodexSessionControlling)?.hasActiveThread == true {
                codexWindowResumeThreadID = nil
            }
            return false
        }
        codexWindowResumeThreadID = codexWindowResumeCandidateThreadID
        return codexControllerHandle != nil
    }

    package func canRetireCodexControllerForWindowChange(isQuiescent: Bool, hasStartupClaim: Bool) -> Bool {
        isQuiescent && activeRunOwnership == nil && !hasStartupClaim
            && codexAuthoritativeActiveTurn == nil && codexAnonymousActiveTurn == nil
    }

    package struct CodexControllerFeatureState: Equatable {
        package var computerUseEnabled: Bool
        package var goalSupportEnabled: Bool
        package var reasoningSummariesEnabled: Bool
        package var memoriesEnabled: Bool
        package var capabilities: CodexCapabilitySettings = .disabled

        package init(
            computerUseEnabled: Bool,
            goalSupportEnabled: Bool,
            reasoningSummariesEnabled: Bool,
            memoriesEnabled: Bool,
            capabilities: CodexCapabilitySettings = .disabled
        ) {
            self.computerUseEnabled = computerUseEnabled
            self.goalSupportEnabled = goalSupportEnabled
            self.reasoningSummariesEnabled = reasoningSummariesEnabled
            self.memoriesEnabled = memoriesEnabled
            self.capabilities = capabilities
        }
    }

    /// Computer Use activation, arming, or negotiated enablement excludes overseer messages.
    package var isExcludedFromOverseerMessages: Bool {
        isCodexComputerUseArmed
            || codexComputerUseArmingRequestID != nil
            || codexControllerFeatureState?.computerUseEnabled == true
    }

    // In-memory authority for this chat, never written to AgentSession persistence. Runtime
    // reconnects and ownership transitions may reuse it; session shutdown and explicit off revoke it.
    package var codexComputerUseArmingRequestID: UUID?
    package var pendingCodexComputerUseActivation: CodexComputerUseActivation?
    package var codexControllerFeatureState: CodexControllerFeatureState?
    package var isCodexComputerUseArmed: Bool {
        pendingCodexComputerUseActivation != nil
    }

    /// Exact controller instance that negotiated cooperative mid-turn steering (`msg_lifecycle_v1` + CLI >= 2.1.322).
    package var claudeCooperativeSteeringControllerID: ObjectIdentifier?

    package var supportsClaudeCooperativeSteeringForCurrentController: Bool {
        guard let controller = claudeController else { return false }
        return claudeCooperativeSteeringControllerID == ObjectIdentifier(controller as AnyObject)
    }

    package var claudeController: (any NativeAgentRuntimeControlling)? {
        didSet {
            if oldValue.map({ ObjectIdentifier($0 as AnyObject) }) != claudeController.map({ ObjectIdentifier($0 as AnyObject) }) {
                claudeCooperativeSteeringControllerID = nil
                invalidateClaudeWakeUsage(includingWindow: true)
            }
        }
    }

    package var acpController: ACPAgentSessionController?
    /// Retained input, not liveness: use only with its exact ownership and restoration binding.
    package var acpWorkspaceAdmission: AgentACPWorkspaceAdmission?

    package var codexEventTask: Task<Void, Never>?
    package var codexEventTaskRunID: UUID?
    package var codexLastEventAt: Date?
    package var codexWatchdogState: AgentCodexWatchdogState = .init()
    package var codexNativeToolLiveness: AgentCodexNativeToolLivenessState = .init()
    /// Turn IDs started during the current run attempt, used to filter stale turnCompleted events.
    package var claudeExpectedTurnIDs: Set<UUID> = []
    package var hasReconciledPersistedCodexCommandStatus: Bool = false
    package var providerTerminalDrainGeneration: UInt64 {
        runLifecycle.providerTerminalDrainGeneration
    }

    package func bumpProviderTerminalDrainGeneration() {
        runLifecycle.bumpProviderTerminalDrainGeneration()
    }

    package var terminalCommitInProgress: Bool {
        runLifecycle.terminalCommitInProgress
    }

    package var lastTerminalCommitRevision: AgentRunTerminalCommitRevision? {
        runLifecycle.lastTerminalCommitRevision
    }

    package var lastTerminalPublicationResult: AgentRunTerminalPublicationResult? {
        runLifecycle.lastTerminalPublicationResult
    }

    #if DEBUG
        package var runAttemptTerminalResources: AgentRunAttemptTerminalResources? {
            runLifecycle.test_terminalResources
        }
    #endif

    /// Handoff payload (injected into provider-facing text on first user send).
    /// Cleared only after the provider accepts the turn.
    package private(set) var pendingHandoffRevision: UInt64 = 0
    package var pendingHandoff: AgentPendingHandoffState = .init() {
        didSet {
            if oldValue != pendingHandoff {
                pendingHandoffRevision &+= 1
                notifyBannerStateChanged()
            }
            if oldValue.executionLocationFailure != pendingHandoff.executionLocationFailure
                || oldValue.providerSwitchDelivery != pendingHandoff.providerSwitchDelivery
                || oldValue.providerSwitchDispatch != pendingHandoff.providerSwitchDispatch
                || oldValue.sourceItemID != pendingHandoff.sourceItemID
                || oldValue.isStagedForSend != pendingHandoff.isStagedForSend
            {
                noteMonitorObservationInputsChanged(also: .presentation)
            }
        }
    }

    /// Session-owned self-compaction state. No restored attempt is executable.
    package var selfCompactState = AgentSelfCompactState() {
        didSet {
            if oldValue != selfCompactState, !subscriptionAccountBinding.blocksProviderOperations { isDirty = true }
            // Only correlated native/ACP completion enters the verified note boundary.
            if let active = selfCompactState.active, active.phase == .awaitingNoteBoundary,
               active.compactTurnSucceeded == true, active.acpCompletionUnverified != true
            {
                selfCompactVerifiedWakeRequestID = active.id
            }
            if selfCompactState.active?.id != selfCompactVerifiedWakeRequestID {
                selfCompactVerifiedWakeRequestID = nil
            }
            noteMonitorObservationInputsChanged()
            if oldValue != selfCompactState {
                notifyBannerStateChanged()
            }
        }
    }

    /// Runtime evidence from the correlated completion coordinator, never restored as authority.
    package var selfCompactVerifiedWakeRequestID: UUID?
    package var selfCompactPersistenceWarning = false

    /// Runtime-only fence: a same-key MCP retry cannot claim a scheduled receipt until the
    /// original reservation's required save has completed.
    package var selfCompactAdmissionPendingID: UUID?

    /// Runtime-only owner/exclusivity fence, rechecked at provider-bound send seams after startup awaits.
    /// A restored attempt has no executable fence and cannot resume dispatch.
    package var selfCompactDispatchIsCurrent: AgentDispatchCondition?
    /// Notes need the same ownership proof, but not the expired compact-start deadline.
    package var selfCompactNoteOwnerIsCurrent: AgentDispatchCondition?

    package func selfCompactNoteDispatchIsCurrent(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        guard (selfCompactNoteOwnerIsCurrent ?? selfCompactDispatchIsCurrent)?() != false else {
            selfCompactNativeCompletion?.cancelUnattemptedNoteIfOwnerLost(dispatchID)
            return false
        }
        return true
    }

    /// Runtime-only timer and note worker; persisted state is deliberately inert on restore.
    package var selfCompactNativeCompletion: AgentSelfCompactNativeCompletionCoordinator? {
        didSet {
            if oldValue !== selfCompactNativeCompletion { oldValue?.cancelRuntimeWork() }
        }
    }

    /// Transcript item IDs present when an ACP self-compact command was issued. Rows added after
    /// this set are the command turn. Not persisted.
    package var selfCompactACPCommandItemIDs: Set<UUID>?

    package var isProviderSelectionLocked: Bool {
        hasSentFirstMessage && !pendingHandoff.defersProviderLockUntilSend
    }

    /// Persistence
    /// Synchronous derived-index maintenance for the runtime store owning this live object.
    package var persistentSessionBindingDidChange: ((_ discardedRecovery: Bool) -> Void)?
    /// Process-local Oracle lifetime is independent of run attempts and parent provider teardown.
    package var oracleBackgroundOwner: OracleBackgroundInvocationRegistry.Owner?
    package var oracleBackgroundDrain: Task<Void, Never>?
    package var oracleBackgroundAwareness = OracleBackgroundAwareness()

    package func installOracleBackgroundOwnerIfDrained(_ owner: OracleBackgroundInvocationRegistry.Owner) -> Bool {
        if let previous = oracleBackgroundOwner, previous != owner,
           !OracleBackgroundInvocationRegistry.shared.isDrained(previous) { return false }
        oracleBackgroundOwner = owner
        return true
    }

    package var bindingRestoration = AgentTabSessionRestorationState() {
        didSet {
            if oldValue != bindingRestoration {
                notifyBannerStateChanged()
            }
        }
    }

    package var activeAgentSessionID: UUID? {
        persistentSessionBindingIdentity?.sessionID
    }

    package private(set) var persistenceMutationGeneration: UInt64 = 0
    package var saveRequestGeneration: UInt64 = 0
    package var parentSessionID: UUID? {
        didSet {
            if parentSessionID != nil { oversight.overseerActivation = nil }
            if parentSessionID != oldValue { invalidateWriterState() }
            if (oldValue == nil) != (parentSessionID == nil) { AgentSessionLinkCandidateReadinessSignal.didChange() }
        }
    }

    package var ownedSubagentOf: UUID?

    package var blocksOwnedSubagentCleanup: Bool {
        let isPreparingMCPControl = currentRestorationBindingToken.map { mcpControlPreparationHolds.values.contains($0) } == true
        return isPreparingMCPControl || runState.isActive || activeRunOwnership != nil || mcpFollowUpRunPending || isComposerSubmissionInFlight
            || pendingSupersedingTurnCompletions > 0 || hasBindingBlockingInteraction
            || !codexFallbackQueue.isEmpty || codexFallbackDispatchInFlight != nil
            || !pendingInstructions.isEmpty || !pendingClaudeSteeringInstructions.isEmpty
            || !pendingACPSteeringInstructions.isEmpty || isSettlingACPBackgroundCompaction
    }

    package var createdByOverseerSessionID: UUID? {
        willSet { if createdByOverseerSessionID != newValue { AgentRuntimeCatalogAdvertisementSignal.didChange() } }
        didSet {
            if createdByOverseerSessionID != nil { oversight.overseerActivation = nil }
        }
    }

    /// Mutable organizational placement (see `AgentSession.organizationalParentID`).
    package var organizationalParentID: UUID?
    package var delegationScopeID: UUID?

    package var hasLoadedPersistedState: Bool = false {
        didSet {
            if oldValue != hasLoadedPersistedState {
                invalidateWriterState()
                noteMonitorObservationInputsChanged()
                AgentSessionLinkCandidateReadinessSignal.didChange()
            }
        }
    }

    package func clearAgentSessionLinkWaitingOnAfterAcceptedTurn() {
        guard oversight.waitingOn != nil else { return }
        oversight.waitingOn = nil
        emitMonitorObservationSignal()
    }

    package var persistedLoadTask: Task<Void, Never>?
    package var activePersistedLoadID: UUID?
    package var lastActivityAt: Date = .init()
    package var lastUserMessageAt: Date?
    package var lastCommandOutputSaveAt: Date?
    package var saveDebounceTask: Task<Void, Never>?
    /// Identifies a pending timer independently of the payload/save revision.
    package var saveDebounceRequestID: UUID?
    package var isDirty: Bool = false {
        didSet {
            if isDirty {
                persistenceMutationGeneration &+= 1
            }
        }
    }

    package var sourceItemsRevision: Int = 0

    /// Sequence tracking
    package var nextSequenceIndex: Int = 0
    package var hostMarkerSequenceGeneration: UInt64 = 0

    package init(
        tabID: UUID,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        reconcileContextWindow: @escaping @MainActor (AgentTabSession) -> Void
    ) {
        self.tabID = tabID
        self.perfRecorder = perfRecorder
        reconcileContextWindowForIdentity = reconcileContextWindow
        codexTurnState.onMonitorObservationInputsChanged = { [weak self] in
            self?.noteMonitorObservationInputsChanged()
        }
        runLifecycle.onIdentityChange = { [weak self] in self?.withdrawStartupCatalog() }
        // The lifecycle facade owns terminal-commit phase state, so bridge it into the explicit
        // oversight change channel from that authority.
        runLifecycle.onTerminalCommitPhaseChange = { [weak self] in
            guard let self else { return }
            noteMonitorObservationInputsChanged()
            guard !terminalCommitInProgress else { return }
            onTerminalCommitSettled?(self)
        }
    }

    deinit {
        applyEditsApprovalSubscriptionTask?.cancel()
        oversightSnoozeDeadlineTask?.cancel()
        oversightPeriodicDeadlineTask?.cancel()
    }

    /// Cancels all ephemeral runtime tasks and clears transient state on this
    /// session. Called by both `prepareSessionForWindowClose` and
    /// `prepareWorkspaceSwitchSessionDiscard` before the VM performs
    /// async teardown (provider dispose, coordinator shutdown, MCP cleanup).
    ///
    /// This method is purely synchronous and touches only AgentTabSession-owned
    /// state. VM-owned interactions (cancelPendingQuestion, approval,
    /// instruction, applyEditsReview, MCP control, run cancellation) remain
    /// on the VM and are called separately by each teardown path.
    package func cancelEphemeralRuntimeState() {
        withdrawDirectSends()
        selfCompactNativeCompletion?.cancelRuntimeWork()
        selfCompactNativeCompletion = nil
        // Without its worker, an active request could never settle and would hold overseer delivery,
        // Auto-wake, and managed Stop until relaunch. Settle or park it before the worker is gone.
        var selfCompact = selfCompactState
        if selfCompact.releaseForRuntimeTeardown() {
            selfCompactState = selfCompact
        }
        selfCompactACPCommandItemIDs = nil
        uiState.cancelEphemeralPresentationTasks()
        claudeSteeringFlushTask?.cancel()
        claudeSteeringFlushTask = nil
        acpSteeringFlushTask?.cancel()
        acpSteeringFlushTask = nil
        acpSteeringFlushID = nil
        acpSteeringAttemptLedger?.closeWithoutClaimingLocalDrafts(reason: "cancelEphemeralRuntimeState")
        acpSteeringAttemptLedger = nil
        clearClaudeReasoningStatus(clearDisplayedStatus: true)
        agentTask?.cancel()
        agentTask = nil
        if hasActiveCodexHookGateOperation {
            resetCodexHookGateBinding()
        }
        codexEventTask?.cancel()
        codexEventTask = nil
        codexEventTaskRunID = nil
        applyEditsApprovalSubscriptionTask?.cancel()
        applyEditsApprovalSubscriptionTask = nil
        applyEditsApprovalSubscriptionID = nil
        oversight.retireSnoozeState()
        oversight.retirePeriodicScheduling()
    }

    package var hasPendingCodexHookReviewRequest: Bool {
        pendingCodexHookReview != nil
    }

    package var hasPendingCodexHookReviewWait: Bool {
        hasPendingCodexHookReviewRequest || codexHookReviewContinuation != nil
    }

    package var hasActiveCodexHookGateOperation: Bool {
        hasPendingCodexHookReviewWait
            || codexHookGateAttemptToken != nil
            || codexHookGateDispatchOwnerToken != nil
            || !codexHookGateCoalescedContinuations.isEmpty
    }

    package func finishCodexHookGateOwnerDispatch(
        token: UUID,
        succeeded: Bool
    ) {
        guard codexHookGateDispatchOwnerToken == token else { return }
        codexHookGateDispatchOwnerToken = nil
        codexHookGateActiveBinding = nil
        codexHookGateOrigin = nil
        let continuations = Array(codexHookGateCoalescedContinuations.values)
        codexHookGateCoalescedContinuations.removeAll()
        for continuation in continuations {
            if succeeded {
                continuation.resume()
            } else {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    package func cancelCodexHookGateCoalescedWaiter(_ waiterID: UUID) {
        codexHookGateCoalescedContinuations.removeValue(forKey: waiterID)?
            .resume(throwing: CancellationError())
    }

    @discardableResult
    package func cancelCodexHookReview() -> Bool {
        let continuation = codexHookReviewContinuation
        let coalescedContinuations = Array(codexHookGateCoalescedContinuations.values)
        guard hasActiveCodexHookGateOperation else { return false }
        codexHookReviewContinuation = nil
        codexHookGateCoalescedContinuations.removeAll()
        pendingCodexHookReview = nil
        codexHookGateAttemptToken = nil
        codexHookGateDispatchOwnerToken = nil
        continuation?.resume(throwing: CancellationError())
        for continuation in coalescedContinuations {
            continuation.resume(throwing: CancellationError())
        }
        return true
    }

    package struct CodexHookGateOrigin: Equatable {
        package let writer: AgentSessionRuntimeStore.WriterIdentity
        package let runID: UUID?
        package let runAttemptID: UUID?

        package init(
            writer: AgentSessionRuntimeStore.WriterIdentity,
            runID: UUID?,
            runAttemptID: UUID?
        ) {
            self.writer = writer
            self.runID = runID
            self.runAttemptID = runAttemptID
        }
    }

    package var codexHookGateOrigin: CodexHookGateOrigin?

    package func resetCodexHookGateBinding() {
        _ = cancelCodexHookReview()
        codexHookGateInventoryFingerprint = nil
        codexHookGateActiveBinding = nil
        codexHookGateOrigin = nil
        codexHookGateBindingMemo = nil
        codexHookGateAudit = nil
    }

    // MARK: - Restoration & Creation Stored State

    /// A negative lifecycle fact read from the holding runtime scopes, not another writer or a
    /// replacement for the earned restoration proof. Installation/removal follows scope membership.
    package var workspaceAdoptionPending: @MainActor () -> Bool = { false }

    package var unboundConversationOrigin: LocalConversationOrigin?

    package var activeCreationSaveOwnerID: UUID? {
        didSet {
            notifyStateChanged()
            if activeCreationSaveOwnerID != oldValue {
                notifyBannerStateChanged()
            }
        }
    }

    /// The fresh writer owns an unbound tab until the first acknowledged transcript.
    /// Only this creation owner may publish its ID, including on a configured retry.
    package struct PendingCarrier {
        package let ownerID: UUID
        package let displayName: String
        package var installed = false
        var configuredPayloadSaved = false

        package init(ownerID: UUID, displayName: String) {
            self.ownerID = ownerID
            self.displayName = displayName
        }
    }

    package var unpublishedCarrier: PendingCarrier?
}
