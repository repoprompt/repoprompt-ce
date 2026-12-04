import Combine
import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore

extension AgentQuietMarkerProducerLifetime {
    @MainActor
    convenience init(wakeID: UUID, binding: AgentSessionRestorationBindingToken, session: AgentTabSession) {
        self.init { [weak session, binding, wakeID] in
            Task { @MainActor in
                guard let session, session.currentRestorationBindingToken == binding else { return }
                session.retireQuietUnmaterializedWake(wakeID)
            }
        }
    }
}

// MARK: - Agent Tab Session

/// Authoritative per-tab Agent Mode state for session binding, creation, runs, and the transcript.
/// Presentation observes this state through the existing session observation callbacks.
@MainActor
final class AgentTabSession: ObservableObject {
    let tabID: UUID
    var quietLedger = AgentRunQuietLedger() {
        didSet {
            guard oldValue.displayCandidate != quietLedger.displayCandidate else { return }
            // Candidate loss may have no source mutation (Stop, uncertainty, successor).
            // Reuse the existing UI refresh owner; never build from this callback.
            derivedTranscriptSyncState = nil
            quietTranscriptDisplayCache = nil
            onQuietDisplayMaskChanged?(self)
        }
    }

    var quietDisplayCandidate: AgentRunQuietLedger.DisplayCandidate? {
        guard let candidate = quietLedger.displayCandidate,
              isCurrentRunAttemptForCurrentBinding(candidate.owner) else { return nil }
        return candidate
    }

    let perfRecorder: any AgentModePerfRecording
    var suppressSourceItemsChanged = false

    /// Canonical runtime source-item suffix. Coordinators and tests mutate this list,
    /// but it only retains the mutable full-detail working turns; older compacted
    /// history lives in `transcript` and should not be rehydrated back into this array.
    @Published var items: [AgentChatItem] = [] {
        didSet {
            guard !suppressSourceItemsChanged else { return }
            if let owner = activeRunOwnership { quietLedger.invalidateRange(owner: owner) }
            let previousIDs = liveItemIDs
            let reconciled = reconcilingQuietCertificates(in: items, previousItems: oldValue)
            if reconciled != items {
                suppressSourceItemsChanged = true
                items = reconciled
                suppressSourceItemsChanged = false
            }
            repairStoredSourceItemsIfNeeded(diagnosticContext: "items.didSet")
            rebuildSourceItemDerivedState()
            reconcileQuietSourceIDs(previousLiveIDs: previousIDs)
            invalidateLocalInputStructure()
            onSourceItemsChanged?(self, .structural)
        }
    }

    var localInputIndex = AgentSessionLinkRetainedLocalInputIndex()
    var localInputCanonicalCommitPending = false
    var localComposerCandidates: [UUID: LocalComposerCandidate] = [:]

    typealias LocalComposerCandidate = AgentLocalComposerCandidate

    /// Identity-only ingress token. No raw draft or provider-formatted text is retained here.
    func registerLocalComposerCandidate(itemID: UUID, at position: Int) -> UUID {
        let token = UUID()
        assert(items.indices.contains(position) && items[position].id == itemID)
        localComposerCandidates[token] = LocalComposerCandidate(itemID: itemID, fence: AgentRunStartStopFence(session: self), position: position)
        return token
    }

    func hasLocalComposerCandidate(itemID: UUID, fence: AgentRunStartStopFence) -> Bool {
        localComposerCandidates.values.contains { $0.itemID == itemID && $0.fence == fence }
    }

    typealias LocalComposerDisposition = AgentLocalComposerDisposition

    @discardableResult
    func settleLocalComposerOrigin(_ token: UUID?, disposition: LocalComposerDisposition) -> Bool {
        guard let token, let candidate = localComposerCandidates.removeValue(forKey: token),
              disposition == .retained,
              candidate.fence.binding == persistentSessionBindingIdentity else { return false }
        if let position = candidate.position {
            guard items.indices.contains(position), items[position].id == candidate.itemID,
                  items[position].kind == .user, items[position].crossSessionAttribution == nil,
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
                  request.crossSessionAttribution == nil,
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
    func reconcileLocalInputWorkingPositions(_ newItems: [AgentChatItem]) {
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
    func reconcileLocalInputBatchDiff(from previousItems: [AgentChatItem], to newItems: [AgentChatItem]) {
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
            // field `Content.project` reads (kind, userInputOrigin, crossSessionAttribution, text).
            if previousItemsByID[record.itemID] == item { continue }
            localInputIndex.replace(item, at: position)
        }
    }

    func installLocalInputSeed(_ seed: AgentSessionLinkRetainedLocalInputIndex.Seed) {
        localInputIndex.install(seed)
        localInputCanonicalCommitPending = false
    }

    #if DEBUG
        var test_unsettledLocalComposerCandidateCount: Int {
            localComposerCandidates.count
        }
    #endif

    func invalidateLocalInputStructure() {
        localComposerCandidates.removeAll()
        localInputIndex.invalidateStructure()
    }

    var transcript: AgentTranscript = .empty {
        didSet {
            localInputCanonicalCommitPending = true
            remoteTranscriptMutationRevision &+= 1
        }
    }

    private(set) var remoteTranscriptMutationRevision: UInt64 = 0
    var baseTranscriptProjection: AgentTranscriptProjection = .empty
    var fullTranscriptProjection: AgentTranscriptProjection = .empty
    var workingTranscriptProjection: AgentTranscriptProjection = .empty
    var transcriptProjection: AgentTranscriptProjection = .empty
    var turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:]
    var archivedTranscriptSnapshot: AgentArchivedTranscriptSnapshot = .empty {
        didSet {
            quietTranscriptDisplayCache = nil
            quietTranscriptArchiveDisplayCache = nil
        }
    }

    var quietTranscriptDisplayCache: AgentQuietTranscriptDisplayCache?
    var quietTranscriptArchiveDisplayCache: AgentQuietTranscriptDisplayCache.Archive?
    var onQuietDisplayMaskChanged: ((AgentTabSession) -> Void)?
    var isCompressedHistoryRevealed: Bool = false
    var isTranscriptWindowExpanded: Bool = false
    var transcriptProjectionProtection: AgentTranscriptProjectionProtection = .none
    var transcriptCanonicalVisibleRowCount: Int = 0
    var transcriptProjectionCounts: AgentTranscriptProjectionCounts = .zero
    var transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot = .init()
    var transcriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot = .empty
    var ephemeralToolResultPayloadByItemID: [UUID: String] = [:]
    var ephemeralToolResultPayloadRevisionByItemID: [UUID: Int] = [:]
    var liveItemIDs: Set<UUID> = []
    var toolCorrelationIndexes = ToolCorrelationIndexes()
    var nextEphemeralToolResultPayloadRevision: Int = 1
    var rawToolResultPayloadRenderRevisionByItemID: [UUID: Int] = [:]
    var onSourceItemsChanged: ((AgentTabSession, AgentSourceItemsMutation) -> Void)?
    var onRunStateChanged: ((AgentTabSession) -> Void)?
    /// Activation went set → cleared/replaced. Fired synchronously from `oversight.didSet`; never
    /// for nil → nil or nil → set.
    var onOverseerActivationRetired: ((AgentTabSession, AgentSessionOverseerActivation) -> Void)?
    /// `bindingTransitionInProgress` went true → false (success, failure, or abandoned-then-finished).
    /// Presentation only.
    var onBindingTransitionSettled: ((AgentTabSession) -> Void)?
    #if DEBUG
        var test_incrementalRetentionCompactionCount = 0
        var test_fullRetentionPayloadMapScannedItemCount = 0
    #endif

    /// Run state
    @Published var runState: AgentSessionRunState = .idle {
        didSet {
            guard runState != oldValue else { return }
            if runState == .waitingForApproval || runState == .waitingForQuestion {
                noteAcceptedTaskInput()
            }
            noteMonitorObservationInputsChanged()
            onRunStateChanged?(self)
        }
    }

    @Published var runningStatusText: String? = nil

    /// Mutates the shared status value; each provider retains its own publication policy.
    /// Shared prompt/approval observations, in their original subscription order.
    func interactionStatePublishers(includeHookGate: Bool) -> [AnyPublisher<Void, Never>] {
        var publishers: [AnyPublisher<Void, Never>] = [
            $waitingPrompt.map { _ in () }.eraseToAnyPublisher(),
            $pendingAskUser.map { _ in () }.eraseToAnyPublisher(),
            $pendingUserInputRequest.map { _ in () }.eraseToAnyPublisher(),
            $pendingApproval.map { _ in () }.eraseToAnyPublisher()
        ]
        if includeHookGate {
            publishers += [
                $pendingCodexHookReview.map { _ in () }.eraseToAnyPublisher(),
                $codexHookGateAudit.map { _ in () }.eraseToAnyPublisher()
            ]
        }
        return publishers + [
            $pendingPermissionsRequest.map { _ in () }.eraseToAnyPublisher(),
            $pendingMCPElicitationRequest.map { _ in () }.eraseToAnyPublisher(),
            $pendingApplyEditsReview.map { _ in () }.eraseToAnyPublisher(),
            $pendingWorktreeMergeReview.map { _ in () }.eraseToAnyPublisher()
        ]
    }

    /// Empty input destination; workflows are deliberately checked by the caller.
    var isEmptyFirstSendDestination: Bool {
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
    var hasEmptyIdleExecutionLocation: Bool {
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

    func updateRunningStatus(_ text: String?, source: RunningStatusSource?) -> Bool {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (normalized?.isEmpty == false) ? normalized : nil
        let normalizedSource = value == nil ? nil : source
        guard runningStatusText != value || runningStatusSource != normalizedSource else { return false }
        runningStatusText = value
        runningStatusSource = normalizedSource
        return true
    }

    /// Ephemeral cancellation generation and managed-stop gate; never persisted.
    var stopState = AgentRunStopState() {
        didSet {
            if oldValue.cancellationGeneration != stopState.cancellationGeneration
                || oldValue.activeManagedStopID != stopState.activeManagedStopID
            {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    var claudeTerminalAnchor: (AgentRunOwnership, AgentRunTerminalCommitBarrier.TerminalAnchor)?
    /// A provider execution that starts after host input owns a fresh assistant segment,
    /// even when its deferred predecessor keeps the same run attempt alive.
    var claudeProviderOutputBoundary: (attemptID: UUID, startSequenceIndex: Int)?
    /// Provider starts already consumed by the current attempt that still need a terminal owner.
    var claudeLiveSuccessorTurnIDs: Set<UUID> = []
    /// Host inputs accepted by Claude for this attempt, regardless of later steer protection.
    var claudeAcceptedHostTurnIDs: Set<UUID> = []

    func acceptClaudeHostTurn(_ turnID: UUID) {
        claudeExpectedTurnIDs.insert(turnID)
        claudeAcceptedHostTurnIDs.insert(turnID)
        let supersededProviderIDs = claudeLiveSuccessorTurnIDs
        for index in pendingClaudeSteeringInstructions.indices
            where pendingClaudeSteeringInstructions[index].targetRunAttemptID == activeRunAttemptID
        {
            pendingClaudeSteeringInstructions[index].supersedingProtectedTurnIDs.subtract(supersededProviderIDs)
        }
        claudeLiveSuccessorTurnIDs.removeAll()
    }

    func terminalAnchor(for ownership: AgentRunOwnership) -> AgentRunTerminalCommitBarrier.TerminalAnchor {
        claudeTerminalAnchor.flatMap { $0.0 == ownership ? $0.1 : nil } ?? .automatic
    }

    var activeAgentRunStartedAt: Date?
    /// Durable identity of the workflow applied to the first accepted run.
    var originWorkflowID: String?
    var originWorkflowDisplayName: String?
    /// Durable start time of the most recently accepted run. Do not derive
    /// this from `activeAgentRunStartedAt`, which is cleared at run end.
    var lastRunStartedAt: Date?

    @discardableResult
    func recordRunMetadataIfAccepted(
        wasActiveBeforeStart: Bool,
        dispatchAccepted: Bool,
        workflow: AgentWorkflowDefinition?,
        startedAt: Date
    ) -> Bool {
        guard !wasActiveBeforeStart, dispatchAccepted else { return false }
        return recordAcceptedRunMetadata(workflow: workflow, startedAt: startedAt)
    }

    @discardableResult
    func recordAcceptedRunMetadata(
        workflow: AgentWorkflowDefinition?,
        startedAt: Date = Date()
    ) -> Bool {
        let previous = (originWorkflowID, originWorkflowDisplayName, lastRunStartedAt)
        if lastRunStartedAt == nil, let workflow {
            originWorkflowID = workflow.id
            originWorkflowDisplayName = workflow.displayName
        }
        lastRunStartedAt = startedAt
        return previous.0 != originWorkflowID
            || previous.1 != originWorkflowDisplayName
            || previous.2 != lastRunStartedAt
    }

    /// Last Auto Effort service choice submitted for this tab, plus a transient in-flight indication.
    /// Neither changes the user's manual model/effort selection or persisted session state.
    var autoEffortFeedback: AutoEffortTurnFeedback?
    var autoEffortJudgmentID: UUID?

    typealias DeferredActiveAgentRunTimerRollback = AgentDeferredActiveAgentRunTimerRollback

    var deferredActiveAgentRunTimerRollback: DeferredActiveAgentRunTimerRollback?

    typealias RunningStatusSource = AgentRunningStatusSource

    typealias CodexReasoningSegmentState = AgentCodexReasoningSegmentState

    typealias AgentTurnRuntimeAnchor = RepoPromptAgentRuntime.AgentTurnRuntimeAnchor

    var runningStatusSource: RunningStatusSource?
    var nativeControlProgressID: UUID?
    var claudeReasoningStatusBuffer: String = ""
    var claudeReasoningStatusPendingText: String?
    var claudeReasoningStatusFlushTask: Task<Void, Never>?
    var codexReasoningSegmentsByKey: [String: CodexReasoningSegmentState] = [:]
    var pendingTurnRuntimeAnchors: [AgentTurnRuntimeAnchor] = []
    var agentMessageRuntimeFootersByItemID: [UUID: AgentMessageRuntimeFooter] = [:]

    /// Tracks whether this session already contains a real user turn.
    /// Provider selection may still remain temporarily editable for a handoff destination
    /// until its first destination-side send succeeds.
    var hasSentFirstMessage: Bool = false

    var deservesProviderVisibleBranchSwitchNote: Bool {
        runState.isActive || providerSessionID != nil || !items.isEmpty || hasSentFirstMessage
    }

    /// Ephemeral location intent for a new manual thread. It is consumed on first send
    /// and intentionally never persisted as session state.
    var pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation = .local
    var composerSubmissionToken = UUID()
    /// Exact pending-start capability; runtime-only and never persisted.
    var composerStartCancellation: AgentComposerStartCancellation?
    var activeComposerSubmitAttempt: AgentComposerSubmitAttempt? {
        didSet {
            // Only the in-flight transition matters to an observer; attempt-internal churn does
            // not change what an overseeing caller can see.
            if (oldValue == nil) != (activeComposerSubmitAttempt == nil) {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    var isComposerSubmissionInFlight: Bool {
        activeComposerSubmitAttempt != nil || composerStartCancellation != nil
    }

    /// These gate delivery readiness and published `idle_for_send`, so wake observers when either
    /// non-published transition changes.
    private var initialWorktreePreparationInProgress = false
    var isPreparingInitialWorktree: Bool {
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
    var executionLocationChangeOwner: UUID?
    var isChangingExecutionLocation: Bool = false {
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
    var isInstallingHandoffWorktreeBindings = false

    var worktreeBindingTransitionOwner: UUID?
    var worktreeBindingTransitionInProgress: Bool = false {
        didSet { worktreeBindingTransitionOwner = nil }
    }

    /// Runtime-only: an execution-worktree change this session requested for itself from its own
    /// live turn, applied at that turn's completed terminal boundary and then continued
    /// automatically. Owned by `AgentSessionWorktreeRuntime`.
    var pendingSelfWorktreeRelocation: AgentSelfWorktreeRelocation? {
        didSet {
            if oldValue != pendingSelfWorktreeRelocation {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Wait/question state
    @Published var waitingPrompt: String? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingAskUser: AgentAskUserPendingState? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingUserInputRequest: AgentRequestUserInputRequest? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingApproval: AgentApprovalRequest? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingCodexHookReview: AgentCodexHookReviewRequest? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    var codexHookReviewContinuation: CheckedContinuation<Void, Error>?
    var codexHookGateCoalescedContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    var codexHookGateGeneration: UInt64 = 0
    var codexHookGateAttemptToken: UUID? {
        didSet { noteMonitorObservationInputsChanged() }
    }

    var codexHookGateDispatchOwnerToken: UUID?
    var codexHookGateInventoryFingerprint: String?
    @Published var codexHookGateAudit: AgentCodexHookGateAudit?
    var codexHookGateBindingMemo: CodexHookGateBindingIdentity?
    var codexHookGateActiveBinding: CodexHookGateBindingIdentity?
    @Published var pendingPermissionsRequest: AgentPermissionsRequest? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingMCPElicitationRequest: AgentMCPElicitationRequest? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingApplyEditsReview: PendingApplyEditsReview? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    @Published var pendingWorktreeMergeReview: PendingWorktreeMergeReview? = nil {
        didSet { noteMonitorObservationInputsChanged() }
    }

    /// Explicit change channel for oversight inputs that are not `@Published`.
    /// A non-replaying subject avoids perturbing unrelated session observers.
    let monitorObservationSignal = PassthroughSubject<Void, Never>()

    /// Every change channel that can move this session's send/wake readiness.
    ///
    /// The merged set is explicit and includes both review publishers. Non-`@Published` readiness
    /// inputs reach it through `monitorObservationSignal`, which is the only way terminal-commit,
    /// follow-up/steering/composer-queue, binding-transition, and hydration changes can wake an
    /// observer.
    ///
    /// Owned here, beside the state it reports on, and shared by both readers: the cross-window
    /// oversight observation and the auto-wake coordinator's settlement wait. Two copies of this list
    /// would be two chances to forget a blocker — and the auto-wake copy forgetting one means an
    /// attempt parks forever waiting for an event that is never published.
    var monitorReadinessChangePublisher: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            $runState.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $items.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $waitingPrompt.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingAskUser.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingUserInputRequest.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingApproval.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingPermissionsRequest.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingMCPElicitationRequest.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingApplyEditsReview.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $pendingWorktreeMergeReview.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            monitorObservationSignal.eraseToAnyPublisher()
        ])
        .eraseToAnyPublisher()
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
    var oversight = AgentSessionOversightState() {
        didSet {
            if let retired = oldValue.overseerActivation, retired != oversight.overseerActivation {
                onOverseerActivationRetired?(self, retired)
            }
            if oldValue.hasPendingAutoWake != oversight.hasPendingAutoWake
                || oldValue.autoWakeSnoozes != oversight.autoWakeSnoozes
            {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    func noteMonitorObservationInputsChanged() {
        invalidatePeriodicIdleSpanIfLocallyBlocked()
        monitorObservationSignal.send(())
    }

    func invalidatePeriodicIdleSpanIfLocallyBlocked() {
        guard oversight.periodicIdleSince != nil,
              !AgentSessionLinkExecutionRuntime.agentSessionLinkPeriodicWakeSessionIsIdle(self) else { return }
        oversight.invalidatePeriodicIdleSpan()
    }

    var queuedUserInputRequests: [AgentRequestUserInputRequest] = []
    var queuedMCPElicitationRequests: [AgentMCPElicitationRequest] = []
    var transcriptViewportState: AgentTranscriptViewportState = .liveBottom
    var transcriptAutoFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState = .armed
    var askUserContinuation: CheckedContinuation<AgentAskUserResponse, Error>?
    var askUserTimeoutTask: Task<Void, Never>?
    var askUserDeadline: DomainInteractionBroker.Deadline?
    var pendingAskUserTimeoutGeneration: UInt64 = 0
    var hasPendingQuestionUI: Bool {
        pendingAskUser != nil || pendingUserInputRequest != nil || pendingMCPElicitationRequest != nil
    }

    var applyEditsApprovalSubscriptionID: UUID?
    var applyEditsApprovalSubscriptionTask: Task<Void, Never>?
    var worktreeMergeReviewWait: AgentWorktreeMergeReviewWait?
    var workflowSessionPolicy: AgentWorkflowAvailability.SessionPolicy {
        .init(taskLabelKind: mcpControlContext?.taskLabelKind, isParented: parentSessionID != nil, isMCPControlled: mcpControlContext != nil)
    }

    /// External MCP control attachment. Its presence and effective task label determine whether this
    /// exact session may act as an oversight observer.
    var mcpControlContext: AgentMCPControlContext? {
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

    var mcpStateObservationCancellable: AnyCancellable?
    var mcpControlCleanupTask: Task<Void, Never>?
    var mcpControlActivationGeneration: UInt64 = 0
    private var mcpControlPreparationHolds: [UUID: AgentSessionRestorationBindingToken] = [:]
    private(set) var codexComputerUseOwnershipTransitionHolds: Set<UUID> = []
    var codexComputerUseRevocationDepth = 0

    /// The domain registration can change before MCP control or its next epoch becomes visible.
    /// Keep that preparation busy for cleanup only while this exact binding owns it.
    func holdMCPControlPreparation(for binding: AgentSessionRestorationBindingToken) -> @MainActor () -> Void {
        let token = UUID()
        mcpControlPreparationHolds[token] = binding
        return { [weak self] in self?.mcpControlPreparationHolds.removeValue(forKey: token) }
    }

    /// A scoped eligibility fence, not link authority. Independent ownership transitions cannot
    /// release each other's hold, and a rebound endpoint still releases its captured session.
    func holdCodexComputerUseAdmission() -> @MainActor () -> Void {
        let token = UUID()
        codexComputerUseOwnershipTransitionHolds.insert(token)
        return { [weak self] in self?.codexComputerUseOwnershipTransitionHolds.remove(token) }
    }

    var mcpFollowUpRunPendingUpdatedAt: Date?
    /// The self-relocation lease only. Any direct setter transfers ownership away from old cleanup.
    var selfWorktreeRelocationFollowUpOwner: UUID?
    var mcpFollowUpRunPending: Bool = false {
        didSet {
            selfWorktreeRelocationFollowUpOwner = nil
            if oldValue != mcpFollowUpRunPending {
                mcpFollowUpRunPendingUpdatedAt = Date()
                noteMonitorObservationInputsChanged()
            }
        }
    }

    var isMCPInstructionDispatchInProgress: Bool = false
    /// Whether this session was originally created by an MCP client.
    var isMCPOriginated: Bool = false {
        didSet {
            if isMCPOriginated { oversight.overseerActivation = nil }
            if oldValue != isMCPOriginated { AgentSessionLinkCandidateReadinessSignal.didChange() }
        }
    }

    /// Lifetime classification for sessions created, controlled, parented, or pending activation through MCP.
    /// A nonzero activation generation remains authoritative after live control is released.
    var isMCPRelated: Bool {
        parentSessionID != nil
            || mcpControlContext != nil
            || isMCPOriginated
            || mcpControlActivationGeneration != 0
    }

    /// Persisted logical-root to worktree bindings for this Agent session.
    var worktreeBindings: [AgentSessionWorktreeBinding] = []
    /// Persisted resumable worktree-merge operations for this Agent session.
    var worktreeMergeOperations: [AgentSessionWorktreeMergeOperation] = []
    /// Permission profile for the current session. Set to `.mcpSafeDefaults`
    /// when MCP control is active, `.userConfigured` otherwise.
    var permissionProfile: AgentProviderPermissionProfile = .userConfigured {
        didSet {
            if permissionProfile != oldValue { permissionProfileDidChange?() }
        }
    }

    var permissionProfileDidChange: (() -> Void)?
    var antigravityPermissionUpdateID: UUID?

    typealias PendingInstruction = AgentRunPendingInstruction

    /// An ACP fallback handed to the scheduled-start task but not yet accepted by a provider.
    /// Stop owns every queued local recovery payload until that start is accepted or withdrawn.
    struct ScheduledACPFollowUp {
        struct QueuedInstruction {
            let instruction: PendingInstruction
            let stopFence: AgentRunStartStopFence
        }

        let id: UUID
        let instruction: PendingInstruction
        let stopFence: AgentRunStartStopFence
        var queuedInstructions: [QueuedInstruction] = []
    }

    var scheduledACPFollowUp: ScheduledACPFollowUp?

    /// Instruction queue for when user sends while agent is not waiting (shared across all runners)
    var pendingInstructions: [PendingInstruction] = [] {
        didSet {
            if oldValue.count != pendingInstructions.count {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    let codexSteerAckTracker = CodexSteerAckTracker()

    /// Claude-only steering queue — carries draft text for restoration on cancel/failure
    struct ClaudeSteeringInstruction: Equatable, Identifiable {
        let id: UUID
        /// The Claude run this steering message was queued against.
        let targetRunID: UUID?
        /// The Claude runner attempt this steering message was queued against.
        let targetRunAttemptID: UUID?
        /// The text we actually send to the provider (may include workflow wrapping, etc.)
        let providerText: String
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        /// The original user-typed text to restore into the composer on failure/cancel.
        let draftText: String
        /// The optimistic user bubble we appended (for potential removal on failure).
        let optimisticUserItemID: UUID?
        let createdAt: Date
        /// Claude turn completions protected by this accepted steering instruction.
        var supersedingProtectedTurnIDs: Set<UUID> = []
        var skipsSlashExpansion = false
        /// Provider-only list after read-only composer preparation; original chips remain recoverable.
        var providerTaggedFileAttachments: [AgentTaggedFileAttachment]?
        /// Managed input keeps the exact admitted writer/resource generation until its write.
        var runtimeInputAdmission: AgentSessionProviderInputRuntime.Admission?
    }

    var pendingClaudeSteeringInstructions: [ClaudeSteeringInstruction] = [] {
        didSet {
            if oldValue.count != pendingClaudeSteeringInstructions.count {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Claude turn IDs whose terminal events should be treated as superseded by accepted steering.
    var claudeSupersedingProtectedTurnIDs: Set<UUID> = []
    /// One installed queue drain. Its identity survives cancellation so an old continuation
    /// cannot clear or recover work belonging to a replacement flush.
    struct ClaudeSteeringFlushTask {
        let id: UUID
        let task: Task<Void, Never>

        func cancel() {
            task.cancel()
        }
    }

    /// Task that drains `pendingClaudeSteeringInstructions` one-by-one, waiting for MCP tool idle between each.
    var claudeSteeringFlushTask: ClaudeSteeringFlushTask?

    /// ACP steering queue — carries text accepted for serialized live steering.
    struct ACPSteeringManagedContext {
        let sink: AgentSessionLinkManagedSteerSink
        let attributedItemID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let attribution: AgentCrossSessionAttribution?

        init(
            sink: AgentSessionLinkManagedSteerSink,
            attributedItemID: UUID,
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            attribution: AgentCrossSessionAttribution?
        ) {
            self.sink = sink
            self.attributedItemID = attributedItemID
            self.endpoint = endpoint
            self.attribution = attribution
        }

        init(
            sink: AgentSessionLinkManagedSteerSink,
            attributedItemID: UUID,
            candidate: AgentSessionLinkEndpointCandidate,
            attribution: AgentCrossSessionAttribution
        ) {
            self.init(
                sink: sink, attributedItemID: attributedItemID,
                endpoint: candidate.domainEndpoint, attribution: attribution
            )
        }
    }

    struct ACPSteeringInstruction: Identifiable {
        let id: UUID
        /// The ACP process run this steering message was queued against.
        let targetRunID: UUID?
        /// The ACP runner attempt this steering message was queued against.
        let targetRunAttemptID: UUID?
        /// The steering text we actually send to the provider (may include workflow wrapping, etc.)
        let providerText: String
        /// The active ACP prompt's user text when this steering was queued. Some
        /// providers drop the cancelled prompt from provider history, so the flush
        /// re-bundles this with `providerText` after session/cancel.
        let interruptedPromptProviderText: String?
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        /// The original user-typed text to restore into the composer on failure/cancel.
        let draftText: String
        /// The optimistic user bubble we appended (for potential removal on failure).
        let optimisticUserItemID: UUID?
        let createdAt: Date
        var managed: ACPSteeringManagedContext?
        var skipsSlashExpansion = false
        /// Provider-only list after read-only composer preparation; original chips remain recoverable.
        var providerTaggedFileAttachments: [AgentTaggedFileAttachment]?
        /// Managed input keeps the exact admitted writer/resource generation until its write.
        var runtimeInputAdmission: AgentSessionProviderInputRuntime.Admission?
    }

    /// Lifecycle disposal withdraws only rows from the exact binding that accepted the steer.
    /// A queued-follow-up receipt is already settled and no longer lives in this steering queue.
    func settlePendingManagedACPSteeringAsNotAccepted() {
        for instruction in pendingACPSteeringInstructions {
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

    var pendingACPSteeringInstructions: [ACPSteeringInstruction] = [] {
        didSet {
            if oldValue.count != pendingACPSteeringInstructions.count {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    /// Task that drains `pendingACPSteeringInstructions` one-by-one, waiting for MCP tool idle between each.
    var acpSteeringFlushTask: Task<Void, Never>?
    /// Identifies the owner so a cancelled old flush cannot clear a successor task on unwind.
    var acpSteeringFlushID: UUID?

    /// Number of upcoming turnCompleted events that should be treated as intermediate
    /// because we successfully queued a follow-up prompt during the same run.
    var pendingSupersedingTurnCompletionsUpdatedAt: Date?
    var pendingSupersedingTurnCompletions: Int = 0 {
        didSet {
            if oldValue != pendingSupersedingTurnCompletions {
                pendingSupersedingTurnCompletionsUpdatedAt = Date()
            }
        }
    }

    // Source compatibility only. Turn storage and its value vocabulary live with the Codex runtime.
    typealias CodexPendingAuthRetryTurn = CodexTurnRuntimeState.PendingAuthRetryTurn
    typealias CodexTurnKind = CodexTurnRuntimeState.TurnKind
    typealias CodexHookGateBindingIdentity = CodexTurnRuntimeState.HookGateBindingIdentity
    typealias CodexAuthoritativeTurnIdentity = CodexTurnRuntimeState.AuthoritativeTurnIdentity
    typealias CodexAnonymousTurnLiveness = CodexTurnRuntimeState.AnonymousTurnLiveness
    typealias CodexFallbackOrigin = CodexTurnRuntimeState.FallbackOrigin
    typealias CodexDispatchSerialGate = CodexTurnRuntimeState.DispatchSerialGate
    typealias CodexFallbackReason = CodexTurnRuntimeState.FallbackReason
    typealias CodexFallbackSubmissionContext = CodexTurnRuntimeState.FallbackSubmissionContext
    typealias CodexFallbackBlockingTurn = CodexTurnRuntimeState.FallbackBlockingTurn
    typealias CodexPendingSteerLifecycleReconciliation = CodexTurnRuntimeState.PendingSteerLifecycleReconciliation
    typealias CodexFallbackQueueState = CodexTurnRuntimeState.FallbackQueueState
    typealias CodexFallbackQueueEntry = CodexTurnRuntimeState.FallbackQueueEntry

    let codexTurnState = CodexTurnRuntimeState()

    var codexPendingTurnKind: CodexTurnKind? {
        get { codexTurnState.pendingTurnKind }
        set { codexTurnState.pendingTurnKind = newValue }
    }

    var codexPendingAuthRetryTurn: CodexPendingAuthRetryTurn? {
        get { codexTurnState.pendingAuthRetryTurn }
        set { codexTurnState.pendingAuthRetryTurn = newValue }
    }

    var codexAuthoritativeActiveTurn: CodexAuthoritativeTurnIdentity? {
        get { codexTurnState.authoritativeActiveTurn }
        set { codexTurnState.authoritativeActiveTurn = newValue }
    }

    var codexAnonymousActiveTurn: CodexAnonymousTurnLiveness? {
        get { codexTurnState.anonymousActiveTurn }
        set { codexTurnState.anonymousActiveTurn = newValue }
    }

    var codexRoutingObservedTurnID: String? {
        get { codexTurnState.routingObservedTurnID }
        set { codexTurnState.routingObservedTurnID = newValue }
    }

    var codexPendingSteerLifecycleReconciliation: CodexPendingSteerLifecycleReconciliation? {
        get { codexTurnState.pendingSteerLifecycleReconciliation }
        set { codexTurnState.pendingSteerLifecycleReconciliation = newValue }
    }

    var codexFallbackQueue: [CodexFallbackQueueEntry] {
        get { codexTurnState.fallbackQueue }
        set { codexTurnState.fallbackQueue = newValue }
    }

    var codexFallbackDispatchInFlight: CodexFallbackQueueEntry? {
        get { codexTurnState.fallbackDispatchInFlight }
        set { codexTurnState.fallbackDispatchInFlight = newValue }
    }

    var codexFallbackHookGateOwnerBlocker: CodexFallbackBlockingTurn? {
        get { codexTurnState.fallbackHookGateOwnerBlocker }
        set { codexTurnState.fallbackHookGateOwnerBlocker = newValue }
    }

    var codexFallbackPumpTask: Task<Void, Never>? {
        get { codexTurnState.fallbackPumpTask }
        set { codexTurnState.fallbackPumpTask = newValue }
    }

    var codexFallbackSuccessorRetryTask: Task<Void, Never>? {
        get { codexTurnState.fallbackSuccessorRetryTask }
        set { codexTurnState.fallbackSuccessorRetryTask = newValue }
    }

    var codexDispatchSerialGate: CodexDispatchSerialGate {
        codexTurnState.dispatchSerialGate
    }

    /// Instruction steering coordination state
    var instructionWait: AgentInstructionWait? {
        didSet { noteMonitorObservationInputsChanged() }
    }

    /// Read-only projections; installation, consumption and cleanup own the exact wait record.
    var instructionContinuation: CheckedContinuation<UserInstructionResponse, Error>? {
        instructionWait?.continuation
    }

    var instructionTimeoutTask: Task<Void, Never>? {
        instructionWait?.timeoutTask
    }

    var instructionWaitID: UUID? {
        instructionWait?.id
    }

    /// Agent run — transient run-attempt lifecycle/settlement state is owned by
    /// the extracted `AgentRunAttemptLifecycle` facade. Run identity is
    /// read-only here; mutation happens only through the named operations
    /// below (`installRunID`, `clearRunID(ifCurrent:)`) or the
    /// host-authoritative `AgentModeProcessRunIdentity.clearProcessRunID(for:)`.
    let runLifecycle = AgentRunAttemptLifecycle()
    var linkStartedAttempt: AgentSessionLinkExecutionRuntime.LinkStartedAttempt?

    var runID: UUID? {
        runLifecycle.currentRunID
    }

    /// Installs the provider process run identity for a starting or resumed
    /// run. The installing path owns the identity until it is cleared.
    func installRunID(_ runID: UUID) {
        runLifecycle.installRunID(runID)
    }

    /// Clears the run ID only when it still matches the caller's run, so a
    /// stale cleanup cannot clear a successor run's identity.
    @discardableResult
    func clearRunID(ifCurrent runID: UUID) -> Bool {
        runLifecycle.clearRunID(ifCurrent: runID)
    }

    var activeRunOwnership: AgentRunOwnership? {
        runLifecycle.activeOwnership
    }

    var activeRunAttemptID: UUID? {
        activeRunOwnership?.attemptID
    }

    /// Acceptance installs this before provider branching. It only forwards an observational wake.
    var observerWaitRelease: (runID: UUID?, attemptID: UUID?, task: Task<Void, Never>)?

    func awaitObserverWaitRelease(runID: UUID, runAttemptID: UUID?) async throws {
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

    var activeRunLiveness: AgentRunLivenessSnapshot? {
        runLifecycle.liveness
    }

    var provider: HeadlessAgentProvider?
    var agentTask: Task<Void, Never>? {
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

    var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            // Usage recorded under another provider must never be reported as this provider's load.
            if selectedAgent != oldValue {
                selectedClaudeEffortRaw = nil
                // The cap came from the previous provider's process; the next process reports its own.
                claudeAutoCompactWindowTokens = nil
                batchingContextVouchSignals {
                    vouchedContextCount = nil
                    vouchedContextWindow = nil
                }
                reconcileContextWindowAfterIdentityChange()
            }
        }
    }

    var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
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
                reconcileContextWindowAfterIdentityChange()
            }
        }
    }

    /// The effective window belongs to a provider and model, so a switch recomputes it at once
    /// rather than leaving the previous identity's window in place until the next usage event.
    private func reconcileContextWindowAfterIdentityChange() {
        guard ClaudeContextUsageEstimator.estimatesUsage(for: selectedAgent) else { return }
        ClaudeContextUsageEstimator.reconcileContextWindow(session: self, createsUsage: false)
    }

    var selectedReasoningEffortRaw: String?
    /// Session-owned Claude effort; shared preferences only seed a missing selection.
    var selectedClaudeEffortRaw: String?
    var persistedReasoningEffortRaw: String? {
        selectedAgent.usesClaudeTooling ? selectedClaudeEffortRaw : selectedReasoningEffortRaw
    }

    /// Capture provider request values at dispatch, without exporting this mutable host object.
    var acpRunInput: AgentACPRunInput {
        AgentACPRunInput(
            agent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            providerSessionID: providerSessionID,
            taskLabelKind: mcpControlContext?.taskLabelKind,
            modelParameterSelections: acpModelParameterSelections
        )
    }

    private var acpModelParameterSelectionRevisionByIdentity: [ACPModelParameterIdentity: UInt64] = [:]
    private var nextACPModelParameterSelectionRevision: UInt64 = 0
    var acpModelParameterSelections: [ACPModelParameterSelection] = [] {
        didSet {
            let oldByIdentity = Self.acpModelParameterSelectionsByIdentity(oldValue)
            let newByIdentity = Self.acpModelParameterSelectionsByIdentity(acpModelParameterSelections)
            for identity in Set(oldByIdentity.keys).union(newByIdentity.keys)
                where oldByIdentity[identity] != newByIdentity[identity]
            {
                advanceACPModelParameterSelectionRevision(for: identity)
            }
        }
    }

    var autoEditEnabled: Bool = true
    /// Volatile ownership for an accepted explicit write. This is intentionally
    /// separate from durable selections so stale asynchronous rollbacks cannot
    /// overwrite a newer selection, including a normalized no-op write.
    func recordAcceptedACPModelParameterWrite(_ selections: [ACPModelParameterSelection]) {
        for selection in ACPModelParameterSelection.normalized(selections) {
            advanceACPModelParameterSelectionRevision(for: selection.identity)
        }
    }

    func acpModelParameterSelectionRevision(for identity: ACPModelParameterIdentity) -> UInt64 {
        acpModelParameterSelectionRevisionByIdentity[identity] ?? 0
    }

    private func advanceACPModelParameterSelectionRevision(for identity: ACPModelParameterIdentity) {
        nextACPModelParameterSelectionRevision &+= 1
        acpModelParameterSelectionRevisionByIdentity[identity] = nextACPModelParameterSelectionRevision
    }

    private static func acpModelParameterSelectionsByIdentity(
        _ selections: [ACPModelParameterSelection]
    ) -> [ACPModelParameterIdentity: ACPModelParameterSelection] {
        selections.reduce(into: [ACPModelParameterIdentity: ACPModelParameterSelection]()) { result, selection in
            result[selection.identity] = selection
        }
    }

    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    /// Draft text for input field
    var draftText: String = "" {
        didSet {
            guard draftText != oldValue else { return }
            draftMutationGeneration &+= 1
        }
    }

    private(set) var draftMutationGeneration: UInt64 = 0

    /// Selected workflow template for next message
    var selectedWorkflow: AgentWorkflowDefinition?
    var userWorkflowSelectionMutationGeneration: UInt64 = 0

    // Pending image attachments for the next user turn
    @Published var pendingFileAttachments: [AgentFileAttachment] = []
    @Published var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] = []
    var attachmentTurnState: AgentModeViewModel.AttachmentTurnState = .idle
    /// `AgentSessions/attachments` of the workspace this turn was sent from, captured when its
    /// images are reserved so a mid-turn workspace switch cannot retain them elsewhere.
    var attachmentRetentionPlacement: AgentSessionAttachmentPlacement?
    var attachmentRetentionRoot: URL? {
        attachmentRetentionPlacement?.location.retainedRoot
    }

    /// Provider session ID for resumption (e.g., Claude CLI session_id)
    var providerSessionID: String? {
        didSet {
            if providerSessionID != oldValue, selectedAgent == .claudeCode {
                invalidateClaudeWakeUsage(includingWindow: true)
            }
        }
    }

    /// The conversation whose current high-pressure episode already received maintenance.
    /// Retired only by measured headroom or replaced by evidence for another conversation.
    var claudeWakeCompactionSpentConversation: String? {
        didSet {
            if claudeWakeCompactionSpentConversation != oldValue { isDirty = true }
        }
    }

    /// Only an actual provider compact boundary advances this (not a `compacting` status).
    var claudeCompactBoundaryID: UUID?

    /// A successful compact must not start a compact/wake loop if the conversation refills.
    var claudeOverflowRecoveryAttemptedConversation: String?

    var activeClaudeContextAutoWakeHold: ClaudeContextAutoWakeHold? {
        guard let hold = oversight.claudeContextAutoWakeHold,
              hold.blocks(provider: selectedAgent, conversationID: providerSessionID) else { return nil }
        return hold
    }

    var claudeContextBlocksAutoWake: Bool {
        activeClaudeContextAutoWakeHold != nil || pendingHandoff.awaitsLocalClaudeOverflowInput
    }

    /// Recovery may release only the hold it actually repaired.
    @discardableResult
    func clearClaudeContextAutoWakeHold(matching hold: ClaudeContextAutoWakeHold) -> Bool {
        guard oversight.claudeContextAutoWakeHold == hold else { return false }
        oversight.claudeContextAutoWakeHold = nil
        noteMonitorObservationInputsChanged()
        return true
    }

    var providerCleanupHandle: ProviderConversationCleanupHandle?
    var subscriptionAccountBinding: AgentSessionSubscriptionBinding = .legacy
    var providerTokenUsageByTurn: [AgentTokenUsagePersist] = []
    var automationTurnAudit: [AgentAutomationTurnAudit] = []

    func updateAutomationAudit(
        turnID: UUID,
        _ update: (inout AgentAutomationTurnAudit) -> Void
    ) {
        guard let index = automationTurnAudit.lastIndex(where: { $0.turnID == turnID }) else { return }
        update(&automationTurnAudit[index])
        isDirty = true
    }

    func appendAutomationAudit(_ record: AgentAutomationTurnAudit) {
        automationTurnAudit.append(record)
        automationTurnAudit = AgentAutomationTurnAudit.retain(automationTurnAudit)
        isDirty = true
    }

    var pendingNonCodexUserInputTokenQueue: [Int] = []
    var activeNonCodexTurnTokenAccumulator: AgentNonCodexTurnTokenAccumulator?

    func beginProviderInitiatedTurnAccounting() {
        invalidateClaudeWakeUsage()
        activeNonCodexTurnTokenAccumulator = .init()
    }

    // Codex native session identifiers and metadata
    var codexConversationID: String?
    var codexRolloutPath: String?
    var codexModel: String?
    var codexReasoningEffort: String?
    @Published var codexContextUsage: AgentContextUsage? = nil
    @Published var contextUsageSnapshot: ContextUsageSnapshot? = nil {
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
        }
    }

    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` from the running Claude-native process's launch
    /// environment, as reported by its runtime init. Not persisted: each launch reports it again.
    /// Cleared when the provider changes or the conversation resets, because it describes one process.
    /// A model switch keeps it: the process and its launch environment stay the same.
    var claudeAutoCompactWindowTokens: Int?

    /// The model's own context capacity as the provider last reported it, before any auto-compact
    /// cap. Persisted with the provider and model it describes.
    var contextWindowCapacity: AgentContextWindowCapacity?

    var contextCompactedAt: Date? {
        didSet {
            // A compaction invalidates the count; the window is unchanged.
            if contextCompactedAt != oldValue {
                vouchedContextCount = nil
                oracleBackgroundAwareness.resetContext()
            }
        }
    }

    /// A context figure and the provider whose own live usage report produced it.
    typealias ContextUsageVouch = AgentContextUsageVouch

    /// The context count and window the selected provider's own live usage reports produced, for
    /// session-link oversight only (the context ring is unaffected). A stored figure is reported only
    /// while it equals its vouch, so any later write with a different value invalidates it. A provider
    /// change clears both, a compaction clears the count, and clearing the usage clears both. Not
    /// persisted, so restored figures are never reported as current load.
    var vouchedContextCount: ContextUsageVouch? {
        didSet {
            contextCountVouchRevision &+= 1
            if vouchedContextCount == nil { vouchedContextCountConfidence = nil }
            noteContextVouchTransition(from: oldValue, to: vouchedContextCount)
            selfCompactNativeCompletion?.noteVouchedContextCount(vouchedContextCount?.tokens)
        }
    }

    var vouchedContextWindow: ContextUsageVouch? {
        didSet { noteContextVouchTransition(from: oldValue, to: vouchedContextWindow) }
    }

    /// How the report that vouched the count obtained it: `exact` for a reported occupancy count,
    /// `bestEffort` for a prompt-count fallback. Estimators may relabel the stored snapshot later
    /// without changing its figures (Claude's end-of-turn rebuild marks it `bestEffort`; a window-only
    /// ACP update does too), so oversight reports how the vouched figure was produced instead.
    var vouchedContextCountConfidence: ContextUsageSnapshotConfidence?

    var contextVouchSignalBatchDepth = 0
    var contextVouchSignalPending = false

    /// The model epoch an ACP `usage_update` occupancy report belongs to, marked for the current
    /// turn only. Consumed at turn finalization and cleared when a turn begins; kept on the session
    /// so it can never outlive or be inherited across session objects.
    typealias ContextOccupancyEpoch = AgentContextOccupancyEpoch

    var acpOccupancyReportThisTurn: ContextOccupancyEpoch?

    /// Bumped by every write to `vouchedContextCount`, including a withdrawal that leaves it `nil`, so
    /// a restore can prove no report touched the count since it was withdrawn.
    var contextCountVouchRevision: UInt64 = 0

    /// True while an overseer-requested compaction turn runs on a runtime without a verified
    /// compaction signal (ACP). Its billed prompt count describes the pre-compaction context, so
    /// only an occupancy report may vouch for a count until the turn ends.
    var contextCountVouchAwaitsOccupancyReport = false

    /// When an ACP compaction that ended its turn instantly (fire-and-forget) stops being protected.
    ///
    /// Until then the provider may still be compacting in the background, where the session's next
    /// prompt cancels the work. Delivery readiness, the published `idle_for_send`, and every
    /// automatic wake treat the session as not idle for the whole span, so a parked `when_sendable`
    /// send, another overseer, or an Auto-wake cannot start that cancelling turn. The session's own
    /// user is never held. Every transition — including expiry — publishes an observation change,
    /// which is what lets parked work resume the moment the hold lifts.
    var acpBackgroundCompactionSettlesAt: Date? {
        didSet {
            if oldValue != acpBackgroundCompactionSettlesAt {
                noteMonitorObservationInputsChanged()
            }
        }
    }

    var acpBackgroundCompactionSettleTask: Task<Void, Never>?

    var codexNeedsReconnect: Bool = false
    var codexNativeStartupDisposition: AgentModeViewModel.CodexNativeStartupDisposition?
    var codexResumeTimeoutState: AgentModeViewModel.CodexResumeTimeoutState = .init()
    // Like resume timeout accounting, this is session-scoped. A changed reference can resume;
    // repeated attempts against the same oversized reference must not spawn another process.
    var codexOversizedResumeTarget: AgentModeViewModel.CodexOversizedResumeTarget?
    var codexToolPreferencesGeneration: Int = 0
    var codexController: (any CodexSessionControlling)? {
        didSet {
            let oldIdentity = oldValue.map { ObjectIdentifier($0) }
            let newIdentity = codexController.map { ObjectIdentifier($0) }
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

    private(set) var codexControllerGeneration = UUID()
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
    var codexSessionLinkCatalogRepairCycle: AgentSessionLinkCodexCatalogRepair.Cycle?
    /// Retained across controller replacements, but not persisted across cold restoration.
    var codexContextWindowSelection: CodexContextWindowPreferences.Selection?
    /// How the current Codex conversation's base instructions were chosen; persisted with the
    /// conversation identity and nil for conversations saved before it was recorded.
    var codexInstructionMode: CodexThreadInstructionMode?

    func clearCodexConversationIdentity() {
        codexConversationID = nil
        codexContextWindowSelection = nil
        codexInstructionMode = nil
    }

    func codexContextWindowForBinding(current: CodexContextWindowPreferences.Selection) -> CodexContextWindowPreferences.Selection {
        if let selection = codexContextWindowSelection { return selection }
        codexContextWindowSelection = current
        return current
    }

    /// The permission profile the current Codex controller was created with.
    /// Used to detect when MCP control changes require controller recycling.
    var codexControllerPermissionProfile: AgentProviderPermissionProfile?
    /// The task label kind the current Codex controller was created with.
    /// Used to detect when role-specific native tool overrides require controller recycling.
    var codexControllerTaskLabelKind: AgentModelCatalog.TaskLabelKind?
    /// The launch/execution directory pair the current Codex controller was created with.
    /// Controller replacement key: the provider is recycled when either directory changes,
    /// e.g. when a session worktree binding moves the execution cwd.
    var codexControllerWorkspacePaths: CodexRuntimeWorkspacePaths?
    struct CodexControllerFeatureState: Equatable {
        var computerUseEnabled: Bool
        var goalSupportEnabled: Bool
        var reasoningSummariesEnabled: Bool
        var memoriesEnabled: Bool
        var capabilities: CodexCapabilitySettings = .disabled
    }

    // In-memory authority for this chat, never written to AgentSession persistence. Runtime
    // reconnects and ownership transitions may reuse it; session shutdown and explicit off revoke it.
    var codexComputerUseArmingRequestID: UUID?
    var pendingCodexComputerUseActivation: CodexComputerUseActivation?
    var codexControllerFeatureState: CodexControllerFeatureState?
    var isCodexComputerUseArmed: Bool {
        pendingCodexComputerUseActivation != nil
    }

    var claudeController: (any NativeAgentRuntimeControlling)? {
        didSet {
            if oldValue.map({ ObjectIdentifier($0 as AnyObject) }) != claudeController.map({ ObjectIdentifier($0 as AnyObject) }) {
                invalidateClaudeWakeUsage(includingWindow: true)
            }
        }
    }

    var acpController: ACPAgentSessionController?
    /// Retained input, not liveness: use only with its exact ownership and restoration binding.
    var acpWorkspaceAdmission: AgentACPWorkspaceAdmission?

    var codexEventTask: Task<Void, Never>?
    var codexEventTaskRunID: UUID?
    var codexLastEventAt: Date?
    var codexWatchdogState: AgentModeViewModel.CodexWatchdogState = .init()
    var codexNativeToolLiveness: AgentModeViewModel.CodexNativeToolLivenessState = .init()
    /// Turn IDs started during the current run attempt, used to filter stale turnCompleted events.
    var claudeExpectedTurnIDs: Set<UUID> = []
    var hasReconciledPersistedCodexCommandStatus: Bool = false
    var activeReasoningItemID: UUID?
    var reasoningItemIDsByGroupID: [String: UUID] = [:]
    var pendingAssistantDelta: String = ""
    var pendingCodexAssistantScope: CodexNativeSessionController.ItemScope?
    var codexAssistantRowIDByScope: [CodexNativeSessionController.ItemScope: UUID] = [:]
    var assistantDeltaFlushTask: Task<Void, Never>?
    var assistantDeltaTaskGeneration: UInt64 = 0
    var assistantDeltaFlushGeneration: UInt64 = 0
    var providerTerminalDrainGeneration: UInt64 {
        runLifecycle.providerTerminalDrainGeneration
    }

    func bumpProviderTerminalDrainGeneration() {
        runLifecycle.bumpProviderTerminalDrainGeneration()
    }

    var terminalCommitInProgress: Bool {
        runLifecycle.terminalCommitInProgress
    }

    var lastTerminalCommitRevision: AgentRunTerminalCommitRevision? {
        runLifecycle.lastTerminalCommitRevision
    }

    var lastTerminalPublicationResult: AgentRunTerminalPublicationResult? {
        runLifecycle.lastTerminalPublicationResult
    }

    #if DEBUG
        var runAttemptTerminalResources: AgentRunAttemptTerminalResources? {
            runLifecycle.test_terminalResources
        }
    #endif

    /// Handoff payload (injected into provider-facing text on first user send).
    /// Cleared only after the provider accepts the turn.
    private(set) var pendingHandoffRevision: UInt64 = 0
    var pendingHandoff: AgentPendingHandoffState = .init() {
        didSet {
            if oldValue != pendingHandoff { pendingHandoffRevision &+= 1 }
            if oldValue.executionLocationFailure != pendingHandoff.executionLocationFailure
                || oldValue.providerSwitchDelivery != pendingHandoff.providerSwitchDelivery
                || oldValue.providerSwitchDispatch != pendingHandoff.providerSwitchDispatch
                || oldValue.sourceItemID != pendingHandoff.sourceItemID
                || oldValue.isStagedForSend != pendingHandoff.isStagedForSend
            {
                noteMonitorObservationInputsChanged()
                objectWillChange.send()
            }
        }
    }

    /// Session-owned self-compaction state. No restored attempt is executable.
    var selfCompactState = AgentSelfCompactState() {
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
        }
    }

    /// Runtime evidence from the correlated completion coordinator, never restored as authority.
    var selfCompactVerifiedWakeRequestID: UUID?
    var selfCompactPersistenceWarning = false

    /// Runtime-only fence: a same-key MCP retry cannot claim a scheduled receipt until the
    /// original reservation's required save has completed.
    var selfCompactAdmissionPendingID: UUID?

    /// Runtime-only owner/exclusivity fence, rechecked at provider-bound send seams after startup awaits.
    /// A restored attempt has no executable fence and cannot resume dispatch.
    var selfCompactDispatchIsCurrent: (@MainActor () -> Bool)?
    /// Notes need the same ownership proof, but not the expired compact-start deadline.
    var selfCompactNoteOwnerIsCurrent: (@MainActor () -> Bool)?

    @MainActor
    func selfCompactNoteDispatchIsCurrent(_ dispatchID: AgentSelfCompactionDispatchID) -> Bool {
        guard (selfCompactNoteOwnerIsCurrent ?? selfCompactDispatchIsCurrent)?() != false else {
            selfCompactNativeCompletion?.cancelUnattemptedNoteIfOwnerLost(dispatchID)
            return false
        }
        return true
    }

    /// Runtime-only timer and note worker; persisted state is deliberately inert on restore.
    var selfCompactNativeCompletion: AgentSelfCompactNativeCompletionCoordinator? {
        didSet {
            if oldValue !== selfCompactNativeCompletion { oldValue?.cancelRuntimeWork() }
        }
    }

    /// Transcript item IDs present when an ACP self-compact command was issued. Rows added after
    /// this set are the command turn. Not persisted.
    var selfCompactACPCommandItemIDs: Set<UUID>?

    var isProviderSelectionLocked: Bool {
        hasSentFirstMessage && !pendingHandoff.defersProviderLockUntilSend
    }

    /// Persistence
    /// Synchronous derived-index maintenance for the runtime store owning this live object.
    var persistentSessionBindingDidChange: (() -> Void)?
    /// Process-local Oracle lifetime is independent of run attempts and parent provider teardown.
    var oracleBackgroundOwner: OracleBackgroundInvocationRegistry.Owner?
    var oracleBackgroundDrain: Task<Void, Never>?
    var oracleBackgroundAwareness = OracleBackgroundAwareness()
    var persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    var activeAgentSessionID: UUID? {
        persistentSessionBindingIdentity?.sessionID
    }

    var bindingTransitionGeneration: UInt64 = 0
    var bindingTransitionInProgress: Bool = false {
        didSet {
            if oldValue != bindingTransitionInProgress {
                noteMonitorObservationInputsChanged()
                AgentSessionLinkCandidateReadinessSignal.didChange()
                if !bindingTransitionInProgress { onBindingTransitionSettled?(self) }
            }
        }
    }

    private(set) var persistenceMutationGeneration: UInt64 = 0
    var saveRequestGeneration: UInt64 = 0
    var parentSessionID: UUID? {
        didSet {
            if parentSessionID != nil { oversight.overseerActivation = nil }
            if (oldValue == nil) != (parentSessionID == nil) { AgentSessionLinkCandidateReadinessSignal.didChange() }
        }
    }

    var ownedSubagentOf: UUID?

    var blocksOwnedSubagentCleanup: Bool {
        let isPreparingMCPControl = currentRestorationBindingToken.map { mcpControlPreparationHolds.values.contains($0) } == true
        return isPreparingMCPControl || runState.isActive || activeRunOwnership != nil || mcpFollowUpRunPending || isComposerSubmissionInFlight
            || pendingSupersedingTurnCompletions > 0 || hasBindingBlockingInteraction
            || !codexFallbackQueue.isEmpty || codexFallbackDispatchInFlight != nil
            || !pendingInstructions.isEmpty || !pendingClaudeSteeringInstructions.isEmpty
            || !pendingACPSteeringInstructions.isEmpty || isSettlingACPBackgroundCompaction
    }

    var createdByOverseerSessionID: UUID? {
        willSet { if createdByOverseerSessionID != newValue { ServerNetworkManager.catalogAdvertisementDidChange() } }
        didSet {
            if createdByOverseerSessionID != nil { oversight.overseerActivation = nil }
        }
    }

    /// Mutable organizational placement (see `AgentSession.organizationalParentID`).
    var organizationalParentID: UUID?
    var delegationScopeID: UUID?

    var hasLoadedPersistedState: Bool = false {
        didSet {
            if oldValue != hasLoadedPersistedState {
                noteMonitorObservationInputsChanged()
                AgentSessionLinkCandidateReadinessSignal.didChange()
            }
        }
    }

    func clearAgentSessionLinkWaitingOnAfterAcceptedTurn() {
        guard oversight.waitingOn != nil else { return }
        oversight.waitingOn = nil
        monitorObservationSignal.send(())
    }

    var authoritativeHydratedBinding: AgentPersistentSessionBindingIdentity?
    var authoritativeHydratedBindingTransitionGeneration: UInt64?
    /// Binding-qualified hydration proof for automatic oversight restoration.
    var restorationReadiness: AgentSessionRestorationReadiness = .unbound {
        willSet {
            if newValue != restorationReadiness { objectWillChange.send() }
        }
        didSet {
            if oldValue != restorationReadiness {
                noteMonitorObservationInputsChanged()
                AgentSessionLinkCandidateReadinessSignal.didChange()
            }
        }
    }

    var persistedLoadTask: Task<Void, Never>?
    var activePersistedLoadID: UUID?
    var lastActivityAt: Date = .init()
    var lastUserMessageAt: Date?
    var lastCommandOutputSaveAt: Date?
    var saveDebounceTask: Task<Void, Never>?
    /// Identifies a pending timer independently of the payload/save revision.
    var saveDebounceRequestID: UUID?
    var isDirty: Bool = false {
        didSet {
            if isDirty {
                persistenceMutationGeneration &+= 1
            }
        }
    }

    var sourceItemsRevision: Int = 0
    var pendingSourceItemsMutationSummary: AgentPendingSourceItemsMutationSummary?
    var pendingDerivedTranscriptRefreshReason: AgentDerivedTranscriptRefreshReason?
    var derivedTranscriptRefreshTask: Task<Void, Never>?
    var derivedTranscriptRefreshGeneration: UInt64 = 0
    var derivedTranscriptSyncState: AgentDerivedTranscriptSyncState?
    var pendingCommandRunningByKey: [String: CodexNativeSessionController.CommandExecutionRunningUpdate] = [:]
    var pendingCommandRunningFlushTask: Task<Void, Never>?
    var pendingCommandRunningFlushUsesLiveOutputDelay: Bool = false
    var bashLiveExecutionByKey: [String: AgentModeViewModel.BashLiveExecutionState] = [:]
    var bashLiveExecutionKeyByTranscriptItemID: [UUID: String] = [:]

    /// Sequence tracking
    var nextSequenceIndex: Int = 0

    var bashLiveExecutionByTranscriptItemID: [UUID: AgentModeViewModel.BashLiveExecutionState] {
        var result: [UUID: AgentModeViewModel.BashLiveExecutionState] = [:]
        for (itemID, key) in bashLiveExecutionKeyByTranscriptItemID {
            guard let state = bashLiveExecutionByKey[key] else { continue }
            result[itemID] = state
        }
        return result
    }

    init(tabID: UUID, perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()) {
        self.tabID = tabID
        self.perfRecorder = perfRecorder
        codexTurnState.onMonitorObservationInputsChanged = { [weak self] in
            self?.noteMonitorObservationInputsChanged()
        }
        // The lifecycle facade owns terminal-commit phase state, so bridge it into the explicit
        // oversight change channel from that authority.
        runLifecycle.onTerminalCommitPhaseChange = { [weak self] in
            guard let self else { return }
            noteMonitorObservationInputsChanged()
            if !terminalCommitInProgress, quietTranscriptDisplayCache == nil, !quietLedger.hiddenSourceIDs.isEmpty {
                onQuietDisplayMaskChanged?(self)
            }
        }
    }

    deinit {
        applyEditsApprovalSubscriptionTask?.cancel()
        oversight.snoozeDeadlineTask?.cancel()
        oversight.periodicDeadlineTask?.cancel()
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
    func cancelEphemeralRuntimeState() {
        selfCompactNativeCompletion?.cancelRuntimeWork()
        selfCompactNativeCompletion = nil
        // Without its worker, an active request could never settle and would hold overseer delivery,
        // Auto-wake, and managed Stop until relaunch. Settle or park it before the worker is gone.
        var selfCompact = selfCompactState
        if selfCompact.releaseForRuntimeTeardown() {
            selfCompactState = selfCompact
        }
        selfCompactACPCommandItemIDs = nil
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
        pendingDerivedTranscriptRefreshReason = nil
        pendingCommandRunningFlushTask?.cancel()
        pendingCommandRunningFlushTask = nil
        pendingCommandRunningByKey.removeAll()
        claudeSteeringFlushTask?.cancel()
        claudeSteeringFlushTask = nil
        acpSteeringFlushTask?.cancel()
        acpSteeringFlushTask = nil
        acpSteeringFlushID = nil
        clearClaudeReasoningStatus(clearDisplayedStatus: true)
        assistantDeltaFlushTask?.cancel()
        assistantDeltaFlushTask = nil
        pendingAssistantDelta = ""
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

    var hasPendingCodexHookReviewRequest: Bool {
        pendingCodexHookReview != nil
    }

    var hasPendingCodexHookReviewWait: Bool {
        hasPendingCodexHookReviewRequest || codexHookReviewContinuation != nil
    }

    var hasActiveCodexHookGateOperation: Bool {
        hasPendingCodexHookReviewWait
            || codexHookGateAttemptToken != nil
            || codexHookGateDispatchOwnerToken != nil
            || !codexHookGateCoalescedContinuations.isEmpty
    }

    func finishCodexHookGateOwnerDispatch(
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

    func cancelCodexHookGateCoalescedWaiter(_ waiterID: UUID) {
        codexHookGateCoalescedContinuations.removeValue(forKey: waiterID)?
            .resume(throwing: CancellationError())
    }

    @discardableResult
    func cancelCodexHookReview() -> Bool {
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

    struct CodexHookGateOrigin: Equatable {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let runID: UUID?
        let runAttemptID: UUID?
    }

    var codexHookGateOrigin: CodexHookGateOrigin?

    func resetCodexHookGateBinding() {
        _ = cancelCodexHookReview()
        codexHookGateInventoryFingerprint = nil
        codexHookGateActiveBinding = nil
        codexHookGateOrigin = nil
        codexHookGateBindingMemo = nil
        codexHookGateAudit = nil
    }

    // MARK: - Restoration, Creation & Quiet Diagnostics Stored State

    /// A negative lifecycle fact read from the holding runtime scopes, not another writer or a
    /// replacement for the earned restoration proof. Installation/removal follows scope membership.
    var workspaceAdoptionPending: @MainActor () -> Bool = { false }

    var unboundConversationOrigin: LocalConversationOrigin?

    @Published var activeCreationSaveOwnerID: UUID?

    #if DEBUG
        var test_beforeQuietMetadataSeal: (() -> Void)?
        var test_observeQuietSealEligibility: ((Bool) -> Void)?
        var test_flushQuietToolObservations: (@MainActor () async -> Bool)?
        var test_quietToolObservationsAreComplete: @MainActor () -> Bool = { true }
        var test_quietDeclarationMembership: ((AIStreamResult) -> Bool)?
        var test_codexQuietDeclarationMembership: ((CodexNativeSessionController.MCPToolIdentity) -> Bool)?
        /// Actual member validation/write visits; excludes source-boundary lookup and array CoW.
        var test_quietMetadataVisitedItems = 0
    #endif
}
