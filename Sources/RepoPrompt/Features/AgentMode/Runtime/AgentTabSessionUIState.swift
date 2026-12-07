import Foundation
import RepoPromptAgentRuntime
import RepoPromptCodexProvider

/// Owned presentation, viewport, transcript-projection cache, and streaming-display buffer state
/// for an `AgentTabSession`. Explicitly separated from authoritative runtime, persistence, and
/// oversight state.
@MainActor
struct AgentTabSessionUIState {
    // MARK: - Viewport & Expansion

    var transcriptViewportState: AgentTranscriptViewportState = .liveBottom
    var transcriptAutoFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState = .armed
    var isCompressedHistoryRevealed: Bool = false
    var isTranscriptWindowExpanded: Bool = false

    // MARK: - Transcript Projection Caches & Derived Refresh Scheduling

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
    var transcriptProjectionProtection: AgentTranscriptProjectionProtection = .none
    var transcriptCanonicalVisibleRowCount: Int = 0
    var transcriptProjectionCounts: AgentTranscriptProjectionCounts = .zero
    var transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot = .init()
    var transcriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot = .empty
    var rawToolResultPayloadRenderRevisionByItemID: [UUID: Int] = [:]
    var agentMessageRuntimeFootersByItemID: [UUID: AgentMessageRuntimeFooter] = [:]
    var pendingSourceItemsMutationSummary: AgentPendingSourceItemsMutationSummary?
    var pendingDerivedTranscriptRefreshReason: AgentDerivedTranscriptRefreshReason?
    var derivedTranscriptRefreshTask: Task<Void, Never>?
    var derivedTranscriptRefreshGeneration: UInt64 = 0
    var derivedTranscriptSyncState: AgentDerivedTranscriptSyncState?

    // MARK: - Transient Auto-Effort Feedback, Running Status & Streaming Display Buffers

    /// Last Auto Effort service choice submitted for this tab, plus a transient in-flight indication.
    /// Neither changes the user's manual model/effort selection or persisted session state.
    var autoEffortFeedback: AutoEffortTurnFeedback?
    var autoEffortJudgmentID: UUID?
    var runningStatusSource: AgentRunningStatusSource?
    var nativeControlProgressID: UUID?
    var claudeReasoningStatusBuffer: String = ""
    var claudeReasoningStatusPendingText: String?
    var claudeReasoningStatusFlushTask: Task<Void, Never>?
    var codexReasoningSegmentsByKey: [String: AgentCodexReasoningSegmentState] = [:]
    var activeReasoningItemID: UUID?
    var reasoningItemIDsByGroupID: [String: UUID] = [:]
    var pendingAssistantDelta: String = ""
    var pendingCodexAssistantScope: CodexNativeSessionController.ItemScope?
    var codexAssistantRowIDByScope: [CodexNativeSessionController.ItemScope: UUID] = [:]
    var assistantDeltaFlushTask: Task<Void, Never>?
    var assistantDeltaTaskGeneration: UInt64 = 0
    var assistantDeltaFlushGeneration: UInt64 = 0
    var pendingCommandRunningByKey: [String: CodexNativeSessionController.CommandExecutionRunningUpdate] = [:]
    var pendingCommandRunningFlushTask: Task<Void, Never>?
    var pendingCommandRunningFlushUsesLiveOutputDelay: Bool = false
    var bashLiveExecutionByKey: [String: AgentModeViewModel.BashLiveExecutionState] = [:]
    var bashLiveExecutionKeyByTranscriptItemID: [UUID: String] = [:]

    mutating func cancelEphemeralPresentationTasks() {
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
        pendingDerivedTranscriptRefreshReason = nil
        pendingCommandRunningFlushTask?.cancel()
        pendingCommandRunningFlushTask = nil
        pendingCommandRunningByKey.removeAll()
        assistantDeltaFlushTask?.cancel()
        assistantDeltaFlushTask = nil
        pendingAssistantDelta = ""
    }
}

@MainActor
extension AgentTabSession {
    var transcriptViewportState: AgentTranscriptViewportState {
        get { uiState.transcriptViewportState }
        set { uiState.transcriptViewportState = newValue }
    }

    var transcriptAutoFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState {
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

    var quietTranscriptDisplayCache: AgentQuietTranscriptDisplayCache? {
        get { uiState.quietTranscriptDisplayCache }
        set { uiState.quietTranscriptDisplayCache = newValue }
    }

    var quietTranscriptArchiveDisplayCache: AgentQuietTranscriptDisplayCache.Archive? {
        get { uiState.quietTranscriptArchiveDisplayCache }
        set { uiState.quietTranscriptArchiveDisplayCache = newValue }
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

    var claudeReasoningStatusPendingText: String? {
        get { uiState.claudeReasoningStatusPendingText }
        set { uiState.claudeReasoningStatusPendingText = newValue }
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

    var pendingAssistantDelta: String {
        get { uiState.pendingAssistantDelta }
        set { uiState.pendingAssistantDelta = newValue }
        _modify { yield &uiState.pendingAssistantDelta }
    }

    var pendingCodexAssistantScope: CodexNativeSessionController.ItemScope? {
        get { uiState.pendingCodexAssistantScope }
        set { uiState.pendingCodexAssistantScope = newValue }
    }

    var codexAssistantRowIDByScope: [CodexNativeSessionController.ItemScope: UUID] {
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

    var pendingCommandRunningByKey: [String: CodexNativeSessionController.CommandExecutionRunningUpdate] {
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

    var bashLiveExecutionByKey: [String: AgentModeViewModel.BashLiveExecutionState] {
        get { uiState.bashLiveExecutionByKey }
        set { uiState.bashLiveExecutionByKey = newValue }
    }

    var bashLiveExecutionKeyByTranscriptItemID: [UUID: String] {
        get { uiState.bashLiveExecutionKeyByTranscriptItemID }
        set { uiState.bashLiveExecutionKeyByTranscriptItemID = newValue }
    }

    var bashLiveExecutionByTranscriptItemID: [UUID: AgentModeViewModel.BashLiveExecutionState] {
        var result: [UUID: AgentModeViewModel.BashLiveExecutionState] = [:]
        for (itemID, key) in uiState.bashLiveExecutionKeyByTranscriptItemID {
            guard let state = uiState.bashLiveExecutionByKey[key] else { continue }
            result[itemID] = state
        }
        return result
    }

    func bashLiveExecution(for transcriptItemID: UUID) -> AgentModeViewModel.BashLiveExecutionState? {
        guard let key = uiState.bashLiveExecutionKeyByTranscriptItemID[transcriptItemID] else { return nil }
        return uiState.bashLiveExecutionByKey[key]
    }

    func setBashLiveExecution(_ state: AgentModeViewModel.BashLiveExecutionState) {
        uiState.bashLiveExecutionByKey[state.executionKey] = state
        uiState.bashLiveExecutionKeyByTranscriptItemID[state.transcriptItemID] = state.executionKey
        lastActivityAt = Date()
    }

    @discardableResult
    func removeBashLiveExecution(forKey key: String) -> AgentModeViewModel.BashLiveExecutionState? {
        guard let removed = uiState.bashLiveExecutionByKey.removeValue(forKey: key) else { return nil }
        uiState.bashLiveExecutionKeyByTranscriptItemID.removeValue(forKey: removed.transcriptItemID)
        lastActivityAt = Date()
        return removed
    }

    @discardableResult
    func removeBashLiveExecution(forTranscriptItemID transcriptItemID: UUID) -> AgentModeViewModel.BashLiveExecutionState? {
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
        claudeReasoningStatusPendingText = nil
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
