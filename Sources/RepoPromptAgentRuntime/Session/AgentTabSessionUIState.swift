import Foundation
import RepoPromptCodexProvider
import RepoPromptDomainRuntime

/// Owned presentation, viewport, transcript-projection cache, and streaming-display buffer state
/// for an `AgentTabSession`. Explicitly separated from authoritative runtime, persistence, and
/// oversight state.
package struct AgentTabSessionUIState {
    // MARK: - Viewport & Expansion

    package var transcriptViewportState: AgentTranscriptViewportState = .liveBottom
    package var transcriptAutoFollowArmingState: AgentTranscriptAutoFollowArmingState = .armed
    package var isCompressedHistoryRevealed: Bool = false
    package var isTranscriptWindowExpanded: Bool = false

    // MARK: - Transcript Projection Caches & Derived Refresh Scheduling

    package var baseTranscriptProjection: AgentTranscriptProjection = .empty
    package var fullTranscriptProjection: AgentTranscriptProjection = .empty
    package var workingTranscriptProjection: AgentTranscriptProjection = .empty
    package var transcriptProjection: AgentTranscriptProjection = .empty
    package var turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:]
    package var archivedTranscriptSnapshot: AgentArchivedTranscriptSnapshot = .empty
    package var transcriptProjectionProtection: AgentTranscriptProjectionProtection = .none
    package var transcriptCanonicalVisibleRowCount: Int = 0
    package var transcriptProjectionCounts: AgentTranscriptProjectionCounts = .zero {
        didSet {
            canonicalProjection = nil
            validatedReplyPresentationProjectionCountsRevision = nil
        }
    }

    /// A revision qualifies the counts and any surviving display prefix together.
    struct CanonicalProjection {
        let revision: UInt64
        var displayedPrefix: AgentTranscriptDisplayPrefix?
    }

    var canonicalProjection: CanonicalProjection?

    package var transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot = .init()
    package var transcriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot = .empty
    package var rawToolResultPayloadRenderRevisionByItemID: [UUID: Int] = [:]
    package var agentMessageRuntimeFootersByItemID: [UUID: AgentMessageRuntimeFooter] = [:]
    package var pendingSourceItemsMutationSummary: AgentPendingSourceItemsMutationSummary?
    package var pendingDerivedTranscriptRefreshReason: AgentDerivedTranscriptRefreshReason?
    package var pendingDerivedTranscriptRefreshUsesLiveOutputDelay = false
    package var derivedTranscriptRefreshReaders: AgentSessionPresentationRuntime.DisplayReaderSnapshot?
    package var derivedTranscriptRefreshMembership: AgentSessionRuntimeStore.MembershipIdentity?
    var isRetryingLiveTranscriptRefresh = false
    package var derivedTranscriptRefreshTask: Task<Void, Never>? {
        didSet {
            isRetryingLiveTranscriptRefresh = false
            if derivedTranscriptRefreshTask == nil {
                pendingDerivedTranscriptRefreshUsesLiveOutputDelay = false
                derivedTranscriptRefreshReaders = nil
                derivedTranscriptRefreshMembership = nil
            }
        }
    }

    package var derivedTranscriptRefreshGeneration: UInt64 = 0
    package var derivedTranscriptSyncState: AgentDerivedTranscriptSyncState?
    package var displayProjectionSyncState: AgentDerivedTranscriptSyncState?
    package var displayProjectionTranscriptRevision: UInt64? {
        didSet {
            // Eviction retires row aliases while the canonical counts remain valid.
            if displayProjectionTranscriptRevision == nil { canonicalProjection?.displayedPrefix = nil }
        }
    }

    /// `remoteTranscriptMutationRevision` at which `transcriptProjectionCounts` was proven to match
    /// `AgentTranscriptProjectionBuilder.projectionCounts(for: transcript, replyPresentation: true)`.
    package var validatedReplyPresentationProjectionCountsRevision: UInt64?

    // MARK: - Transient Auto-Effort Feedback, Running Status & Streaming Display Buffers

    /// Last Auto Effort service choice submitted for this tab, plus a transient in-flight indication.
    /// Neither changes the user's manual model/effort selection or persisted session state.
    package var autoEffortFeedback: AutoEffortTurnFeedback?
    package var autoEffortJudgmentID: UUID?
    package var runningStatusSource: AgentRunningStatusSource?
    package var nativeControlProgressID: UUID?
    package var claudeReasoningStatusBuffer: String = ""
    package var claudeReasoningLastPreviewNanos: UInt64?
    package var claudeReasoningStatusFlushTask: Task<Void, Never>?
    package var codexReasoningSegmentsByKey: [String: AgentCodexReasoningSegmentState] = [:]
    package var activeReasoningItemID: UUID?
    package var reasoningItemIDsByGroupID: [String: UUID] = [:]

    struct CodexAssistantCache {
        let rowID: UUID?
        var revision: Int
        var committed = CodexAssistantNormalizationState()
        var includingPending: CodexAssistantNormalizationState?
    }

    var codexAssistantCache: CodexAssistantCache?
    fileprivate(set) var hasPendingCodexText = false
    package fileprivate(set) var pendingAssistantDelta: String = ""
    package var pendingCodexAssistantScope: CodexItemScope?
    package var codexAssistantRowIDByScope: [CodexItemScope: UUID] = [:]
    var assistantDeltaMembership: AgentSessionRuntimeStore.MembershipIdentity?
    package var assistantDeltaFlushTask: Task<Void, Never>?
    package var assistantDeltaTaskGeneration: UInt64 = 0
    package var assistantDeltaFlushGeneration: UInt64 = 0
    package var pendingCommandRunningByKey: [String: CodexCommandExecutionRunningUpdate] = [:]
    package var pendingCommandRunningFlushTask: Task<Void, Never>?
    package var pendingCommandRunningFlushUsesLiveOutputDelay: Bool = false
    package var bashLiveExecutionByKey: [String: AgentBashLiveExecutionState] = [:]
    package var bashLiveExecutionKeyByTranscriptItemID: [UUID: String] = [:]

    package mutating func cancelEphemeralPresentationTasks() {
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
        pendingDerivedTranscriptRefreshReason = nil
        pendingCommandRunningFlushTask?.cancel()
        pendingCommandRunningFlushTask = nil
        pendingCommandRunningByKey.removeAll()
        assistantDeltaFlushTask?.cancel()
        assistantDeltaFlushTask = nil
        pendingAssistantDelta = ""
        hasPendingCodexText = false
        assistantDeltaMembership = nil
        codexAssistantCache = nil
    }
}

package extension AgentTabSession {
    var transcriptViewportState: AgentTranscriptViewportState {
        get { uiState.transcriptViewportState }
        set { uiState.transcriptViewportState = newValue }
    }

    var transcriptAutoFollowArmingState: AgentTranscriptAutoFollowArmingState {
        get { uiState.transcriptAutoFollowArmingState }
        set { uiState.transcriptAutoFollowArmingState = newValue }
    }

    var isCompressedHistoryRevealed: Bool {
        get { uiState.isCompressedHistoryRevealed }
        set { uiState.isCompressedHistoryRevealed = newValue }
    }

    var isTranscriptWindowExpanded: Bool {
        get { uiState.isTranscriptWindowExpanded }
        set { uiState.isTranscriptWindowExpanded = newValue }
    }

    var baseTranscriptProjection: AgentTranscriptProjection {
        get { uiState.baseTranscriptProjection }
        set { uiState.baseTranscriptProjection = newValue }
    }

    var fullTranscriptProjection: AgentTranscriptProjection {
        get { uiState.fullTranscriptProjection }
        set { uiState.fullTranscriptProjection = newValue }
    }

    var workingTranscriptProjection: AgentTranscriptProjection {
        get { uiState.workingTranscriptProjection }
        set { uiState.workingTranscriptProjection = newValue }
    }

    var transcriptProjection: AgentTranscriptProjection {
        get { uiState.transcriptProjection }
        set { uiState.transcriptProjection = newValue }
    }

    var turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache] {
        get { uiState.turnProjectionCaches }
        set { uiState.turnProjectionCaches = newValue }
        _modify { yield &uiState.turnProjectionCaches }
    }

    var archivedTranscriptSnapshot: AgentArchivedTranscriptSnapshot {
        get { uiState.archivedTranscriptSnapshot }
        set { uiState.archivedTranscriptSnapshot = newValue }
    }

    var transcriptProjectionProtection: AgentTranscriptProjectionProtection {
        get { uiState.transcriptProjectionProtection }
        set { uiState.transcriptProjectionProtection = newValue }
    }

    var transcriptCanonicalVisibleRowCount: Int {
        get { uiState.transcriptCanonicalVisibleRowCount }
        set { uiState.transcriptCanonicalVisibleRowCount = newValue }
    }

    var transcriptProjectionCounts: AgentTranscriptProjectionCounts {
        get { uiState.transcriptProjectionCounts }
        set { uiState.transcriptProjectionCounts = newValue }
    }

    var transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot {
        get { uiState.transcriptAnalyticsSnapshot }
        set { uiState.transcriptAnalyticsSnapshot = newValue }
    }

    var transcriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot {
        get { uiState.transcriptPerformanceSnapshot }
        set { uiState.transcriptPerformanceSnapshot = newValue }
    }

    var rawToolResultPayloadRenderRevisionByItemID: [UUID: Int] {
        get { uiState.rawToolResultPayloadRenderRevisionByItemID }
        set { uiState.rawToolResultPayloadRenderRevisionByItemID = newValue }
    }

    var agentMessageRuntimeFootersByItemID: [UUID: AgentMessageRuntimeFooter] {
        get { uiState.agentMessageRuntimeFootersByItemID }
        set { uiState.agentMessageRuntimeFootersByItemID = newValue }
        _modify { yield &uiState.agentMessageRuntimeFootersByItemID }
    }

    var pendingSourceItemsMutationSummary: AgentPendingSourceItemsMutationSummary? {
        get { uiState.pendingSourceItemsMutationSummary }
        set { uiState.pendingSourceItemsMutationSummary = newValue }
    }

    var pendingDerivedTranscriptRefreshReason: AgentDerivedTranscriptRefreshReason? {
        get { uiState.pendingDerivedTranscriptRefreshReason }
        set { uiState.pendingDerivedTranscriptRefreshReason = newValue }
    }

    var pendingDerivedTranscriptRefreshUsesLiveOutputDelay: Bool {
        get { uiState.pendingDerivedTranscriptRefreshUsesLiveOutputDelay }
        set { uiState.pendingDerivedTranscriptRefreshUsesLiveOutputDelay = newValue }
    }

    var derivedTranscriptRefreshReaders: AgentSessionPresentationRuntime.DisplayReaderSnapshot? {
        get { uiState.derivedTranscriptRefreshReaders }
        set { uiState.derivedTranscriptRefreshReaders = newValue }
    }

    var derivedTranscriptRefreshMembership: AgentSessionRuntimeStore.MembershipIdentity? {
        get { uiState.derivedTranscriptRefreshMembership }
        set { uiState.derivedTranscriptRefreshMembership = newValue }
    }

    var derivedTranscriptRefreshTask: Task<Void, Never>? {
        get { uiState.derivedTranscriptRefreshTask }
        set { uiState.derivedTranscriptRefreshTask = newValue }
    }

    var derivedTranscriptRefreshGeneration: UInt64 {
        get { uiState.derivedTranscriptRefreshGeneration }
        set { uiState.derivedTranscriptRefreshGeneration = newValue }
    }

    var derivedTranscriptSyncState: AgentDerivedTranscriptSyncState? {
        get { uiState.derivedTranscriptSyncState }
        set { uiState.derivedTranscriptSyncState = newValue }
    }

    var displayProjectionSyncState: AgentDerivedTranscriptSyncState? {
        get { uiState.displayProjectionSyncState }
        set { uiState.displayProjectionSyncState = newValue }
    }

    /// The display can lag the canonical transcript even if the source revision did not move.
    var displayProjectionMatchesTranscript: Bool {
        displayProjectionTranscriptRevision == remoteTranscriptMutationRevision
    }

    var displayProjectionTranscriptRevision: UInt64? {
        get { uiState.displayProjectionTranscriptRevision }
        set { uiState.displayProjectionTranscriptRevision = newValue }
    }

    var autoEffortFeedback: AutoEffortTurnFeedback? {
        get { uiState.autoEffortFeedback }
        set { uiState.autoEffortFeedback = newValue }
    }

    var autoEffortJudgmentID: UUID? {
        get { uiState.autoEffortJudgmentID }
        set { uiState.autoEffortJudgmentID = newValue }
    }

    var runningStatusSource: RunningStatusSource? {
        get { uiState.runningStatusSource }
        set { uiState.runningStatusSource = newValue }
    }

    var nativeControlProgressID: UUID? {
        get { uiState.nativeControlProgressID }
        set { uiState.nativeControlProgressID = newValue }
    }

    var claudeReasoningStatusBuffer: String {
        get { uiState.claudeReasoningStatusBuffer }
        set { uiState.claudeReasoningStatusBuffer = newValue }
        _modify { yield &uiState.claudeReasoningStatusBuffer }
    }

    var claudeReasoningLastPreviewNanos: UInt64? {
        get { uiState.claudeReasoningLastPreviewNanos }
        set { uiState.claudeReasoningLastPreviewNanos = newValue }
    }

    var claudeReasoningStatusFlushTask: Task<Void, Never>? {
        get { uiState.claudeReasoningStatusFlushTask }
        set { uiState.claudeReasoningStatusFlushTask = newValue }
    }

    var codexReasoningSegmentsByKey: [String: CodexReasoningSegmentState] {
        get { uiState.codexReasoningSegmentsByKey }
        set { uiState.codexReasoningSegmentsByKey = newValue }
        _modify { yield &uiState.codexReasoningSegmentsByKey }
    }

    var activeReasoningItemID: UUID? {
        get { uiState.activeReasoningItemID }
        set { uiState.activeReasoningItemID = newValue }
    }

    var reasoningItemIDsByGroupID: [String: UUID] {
        get { uiState.reasoningItemIDsByGroupID }
        set { uiState.reasoningItemIDsByGroupID = newValue }
        _modify { yield &uiState.reasoningItemIDsByGroupID }
    }

    private func codexAssistantCache(at index: Int?) -> AgentTabSessionUIState.CodexAssistantCache {
        let rowID = index.map { items[$0].id }
        if let cache = uiState.codexAssistantCache, cache.rowID == rowID, cache.revision == sourceItemsRevision {
            return cache
        }
        var cache = AgentTabSessionUIState.CodexAssistantCache(rowID: rowID, revision: sourceItemsRevision)
        if let index { cache.committed.append(items[index].text) }
        return cache
    }

    func enqueueCodexAssistantText(_ delta: String, at index: Int?) {
        var cache = codexAssistantCache(at: index)
        var state = cache.includingPending ?? cache.committed
        if cache.includingPending == nil { state.append(pendingAssistantDelta) }
        let normalized = state.normalizedDelta(delta, row: index.map { items[$0].text } ?? "", pending: pendingAssistantDelta)
        state.append(normalized)
        uiState.hasPendingCodexText = true
        uiState.pendingAssistantDelta += normalized
        cache.includingPending = state
        uiState.codexAssistantCache = cache
    }

    func flushCodexAssistantText(_ delta: String, at index: Int) {
        var cache = codexAssistantCache(at: index)
        // A split first word may qualify only now. Never promote the enqueue result blindly.
        let normalized = cache.committed.normalizedDelta(delta, row: items[index].text)
        cache.committed.append(normalized)
        // Both mutation paths advance once before notifying observers. An intervening edit
        // invalidates this prediction; never stamp it with a revision read after callbacks.
        cache.revision &+= 1
        cache.includingPending = nil
        uiState.codexAssistantCache = cache
        if !appendAssistantText(normalized, at: index) {
            // An explicitly scoped late delta may target a sealed row.
            mutateItem(at: index) { $0.text += normalized }
        }
    }

    var pendingAssistantDelta: String {
        get { uiState.pendingAssistantDelta }
        // Invalidate on any outside write, even a same-length replacement. Keep += in place.
        set {
            uiState.codexAssistantCache?.includingPending = nil
            uiState.hasPendingCodexText = false
            uiState.assistantDeltaMembership = nil
            uiState.pendingAssistantDelta = newValue
        }
        _modify {
            uiState.codexAssistantCache?.includingPending = nil
            uiState.hasPendingCodexText = false
            yield &uiState.pendingAssistantDelta
        }
    }

    var pendingCodexAssistantScope: CodexItemScope? {
        get { uiState.pendingCodexAssistantScope }
        set { uiState.pendingCodexAssistantScope = newValue }
    }

    var codexAssistantRowIDByScope: [CodexItemScope: UUID] {
        get { uiState.codexAssistantRowIDByScope }
        set { uiState.codexAssistantRowIDByScope = newValue }
        _modify { yield &uiState.codexAssistantRowIDByScope }
    }

    var assistantDeltaFlushTask: Task<Void, Never>? {
        get { uiState.assistantDeltaFlushTask }
        set { uiState.assistantDeltaFlushTask = newValue }
    }

    var assistantDeltaTaskGeneration: UInt64 {
        get { uiState.assistantDeltaTaskGeneration }
        set { uiState.assistantDeltaTaskGeneration = newValue }
    }

    var assistantDeltaFlushGeneration: UInt64 {
        get { uiState.assistantDeltaFlushGeneration }
        set { uiState.assistantDeltaFlushGeneration = newValue }
    }

    var pendingCommandRunningByKey: [String: CodexCommandExecutionRunningUpdate] {
        get { uiState.pendingCommandRunningByKey }
        set { uiState.pendingCommandRunningByKey = newValue }
        _modify { yield &uiState.pendingCommandRunningByKey }
    }

    var pendingCommandRunningFlushTask: Task<Void, Never>? {
        get { uiState.pendingCommandRunningFlushTask }
        set { uiState.pendingCommandRunningFlushTask = newValue }
    }

    var pendingCommandRunningFlushUsesLiveOutputDelay: Bool {
        get { uiState.pendingCommandRunningFlushUsesLiveOutputDelay }
        set { uiState.pendingCommandRunningFlushUsesLiveOutputDelay = newValue }
    }

    var bashLiveExecutionByKey: [String: AgentBashLiveExecutionState] {
        get { uiState.bashLiveExecutionByKey }
        set { uiState.bashLiveExecutionByKey = newValue }
    }

    var bashLiveExecutionKeyByTranscriptItemID: [UUID: String] {
        get { uiState.bashLiveExecutionKeyByTranscriptItemID }
        set { uiState.bashLiveExecutionKeyByTranscriptItemID = newValue }
    }

    var bashLiveExecutionByTranscriptItemID: [UUID: AgentBashLiveExecutionState] {
        var result: [UUID: AgentBashLiveExecutionState] = [:]
        for (itemID, key) in uiState.bashLiveExecutionKeyByTranscriptItemID {
            guard let state = uiState.bashLiveExecutionByKey[key] else { continue }
            result[itemID] = state
        }
        return result
    }

    func setBashLiveExecution(_ state: AgentBashLiveExecutionState) {
        uiState.bashLiveExecutionByKey[state.executionKey] = state
        uiState.bashLiveExecutionKeyByTranscriptItemID[state.transcriptItemID] = state.executionKey
        lastActivityAt = Date()
    }

    @discardableResult
    func removeBashLiveExecution(forKey key: String) -> AgentBashLiveExecutionState? {
        guard let removed = uiState.bashLiveExecutionByKey.removeValue(forKey: key) else { return nil }
        uiState.bashLiveExecutionKeyByTranscriptItemID.removeValue(forKey: removed.transcriptItemID)
        lastActivityAt = Date()
        return removed
    }

    @discardableResult
    func removeBashLiveExecution(forTranscriptItemID transcriptItemID: UUID) -> AgentBashLiveExecutionState? {
        guard let key = uiState.bashLiveExecutionKeyByTranscriptItemID[transcriptItemID] else { return nil }
        return removeBashLiveExecution(forKey: key)
    }

    func clearBashLiveExecutions() {
        guard !uiState.bashLiveExecutionByKey.isEmpty || !uiState.bashLiveExecutionKeyByTranscriptItemID.isEmpty else { return }
        uiState.bashLiveExecutionByKey.removeAll()
        uiState.bashLiveExecutionKeyByTranscriptItemID.removeAll()
        lastActivityAt = Date()
    }

    @discardableResult
    func setRunningStatus(_ text: String?, source: RunningStatusSource?) -> Bool {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (normalized?.isEmpty == false) ? normalized : nil
        let normalizedSource = value == nil ? nil : source
        guard runningStatusText != value || runningStatusSource != normalizedSource else { return false }
        runningStatusText = value
        runningStatusSource = normalizedSource
        return true
    }

    @discardableResult
    func clearClaudeReasoningStatus(clearDisplayedStatus: Bool = true) -> Bool {
        claudeReasoningStatusBuffer = ""
        claudeReasoningLastPreviewNanos = nil
        claudeReasoningStatusFlushTask?.cancel()
        claudeReasoningStatusFlushTask = nil
        guard clearDisplayedStatus, runningStatusSource == .reasoning else { return false }
        return setRunningStatus(nil, source: nil)
    }

    var shouldSurfaceInteractionsInUI: Bool {
        true
    }

    var uiWaitingPrompt: String? {
        shouldSurfaceInteractionsInUI ? waitingPrompt : nil
    }

    var uiPendingAskUser: AgentAskUserPendingState? {
        shouldSurfaceInteractionsInUI ? pendingAskUser : nil
    }

    var uiPendingUserInputRequest: AgentRequestUserInputRequest? {
        shouldSurfaceInteractionsInUI ? pendingUserInputRequest : nil
    }

    var uiPendingApproval: AgentApprovalRequest? {
        shouldSurfaceInteractionsInUI ? pendingApproval : nil
    }

    var uiPendingCodexHookReview: AgentCodexHookReviewRequest? {
        shouldSurfaceInteractionsInUI ? pendingCodexHookReview : nil
    }

    var uiPendingPermissionsRequest: AgentPermissionsRequest? {
        shouldSurfaceInteractionsInUI ? pendingPermissionsRequest : nil
    }

    var uiPendingMCPElicitationRequest: AgentMCPElicitationRequest? {
        shouldSurfaceInteractionsInUI ? pendingMCPElicitationRequest : nil
    }

    var uiPendingApplyEditsReview: PendingApplyEditsReview? {
        shouldSurfaceInteractionsInUI ? pendingApplyEditsReview : nil
    }

    var uiPendingWorktreeMergeReview: PendingWorktreeMergeReview? {
        shouldSurfaceInteractionsInUI ? pendingWorktreeMergeReview : nil
    }
}
